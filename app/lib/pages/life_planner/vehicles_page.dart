// v2.0 车辆全生命周期（方案 §4.5.3 #10 / P3）。
//
// CRUD（service vehicles：owner_id/name/plate_no/purchase_date/insurance_expiry/
// inspection_expiry/etc_expiry/maintenance_next_km/maintenance_next_date/current_km/
// violations_notes/notes）+ vehicleAlerts（保险/年检/ETC/保养日期+里程）。

import 'package:flutter/material.dart';
import '../../widgets/oil_price_card.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../services/app_state.dart';
import '../../services/life_planner_service.dart';
import '../../services/population_store.dart';
import '../../utils/life_planner_utils.dart';
import '../../utils/population_utils.dart';
import '../../utils/vehicle_restriction.dart';
import '../../widgets/common/app_picker_fields.dart';
import 'handover_notes_page.dart';
import 'planner_common.dart';

class VehiclesPage extends StatefulWidget {
  const VehiclesPage({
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
  State<VehiclesPage> createState() => _VehiclesPageState();
}

class _VehiclesPageState extends State<VehiclesPage> {
  static const String _path = 'vehicles';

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

  Future<void> _saveRow(Map<String, dynamic> row, String okMessage) async {
    try {
      await _svc.save(_path, row);
      if (mounted) plannerSnack(context, okMessage);
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _updateKm(Map<String, dynamic> v) async {
    final ctrl = TextEditingController(
      text: ((v['current_km'] as num?)?.toInt() ?? 0).toString(),
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('更新当前里程'),
        content: TextField(
          key: const ValueKey('vehicle-km-input'),
          controller: ctrl,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(labelText: '当前里程（km）', suffixText: 'km'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            key: const ValueKey('vehicle-km-save'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final km = int.tryParse(ctrl.text.trim());
    if (km == null || km < 0) {
      if (mounted) plannerSnack(context, '请输入有效里程', error: true);
      return;
    }
    await _saveRow(<String, dynamic>{...v, 'current_km': km}, '已更新里程');
  }

  Future<void> _deleteVehicle(Map<String, dynamic> v) async {
    final id = (v['id'] ?? '').toString();
    if (id.isEmpty) return;
    final ok = await plannerConfirm(
      context,
      title: '删除车辆',
      message: '确定删除「${v['name'] ?? v['plate_no'] ?? '车辆'}」吗？',
    );
    if (!ok) return;
    try {
      await _svc.delete(_path, id);
      if (mounted) plannerSnack(context, '已删除车辆');
    } catch (e) {
      if (mounted) plannerSnack(context, plannerErrorText(e), error: true);
    }
  }

  Future<void> _openViolationForm({
    required Map<String, dynamic> vehicle,
    Map<String, dynamic>? existing,
  }) async {
    final occurred = popParseDate(existing?['occurred_at']);
    var date = occurred == null
        ? plannerYmd(DateTime.now())
        : plannerYmd(occurred);
    var time = occurred == null
        ? '09:00'
        : '${plannerTwo(occurred.hour)}:${plannerTwo(occurred.minute)}';
    final locationCtrl =
        TextEditingController(text: (existing?['location'] ?? '').toString());
    final reasonCtrl =
        TextEditingController(text: (existing?['reason'] ?? '').toString());
    final pointsCtrl = TextEditingController(
      text: existing?['points'] == null ? '' : plannerNum(existing!['points']).toString(),
    );
    final fineCtrl = TextEditingController(
      text: existing?['fine'] == null ? '' : plannerNum(existing!['fine']).toString(),
    );
    var handled = existing == null ? false : violationHandled(existing);
    var error = '';
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? '登记违章（手工）' : '编辑违章（手工）'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '未配置授权违章查询源，以下为手工记录，保存时自动写入记录时间。',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: AppDatePickerField(
                        key: const ValueKey('violation-form-date'),
                        label: '违章日期',
                        value: date,
                        onChanged: (v) => setS(() => date = v ?? date),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: AppTimePickerField(
                        key: const ValueKey('violation-form-time'),
                        label: '时间',
                        value: time,
                        onChanged: (v) => setS(() => time = v ?? time),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('violation-form-location'),
                  controller: locationCtrl,
                  decoration: const InputDecoration(labelText: '地点（选填）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('violation-form-reason'),
                  controller: reasonCtrl,
                  decoration: const InputDecoration(labelText: '违章原因（选填）'),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('violation-form-points'),
                        controller: pointsCtrl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: '扣分（选填）'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('violation-form-fine'),
                        controller: fineCtrl,
                        keyboardType:
                            const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: '罚款（元，选填）'),
                      ),
                    ),
                  ],
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('已处理'),
                  value: handled,
                  onChanged: (v) => setS(() => handled = v),
                ),
                if (error.isNotEmpty)
                  Text(
                    error,
                    style: TextStyle(
                      color: Theme.of(ctx).colorScheme.error,
                      fontSize: 12.5,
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
              key: const ValueKey('violation-form-save'),
              onPressed: () {
                final pointsRaw = pointsCtrl.text.trim();
                final points = pointsRaw.isEmpty ? 0 : int.tryParse(pointsRaw);
                if (points == null || points < 0 || points > 12) {
                  setS(() => error = '扣分请输入 0-12 的数字');
                  return;
                }
                final fineRaw = fineCtrl.text.trim();
                final fine = fineRaw.isEmpty ? 0.0 : plannerParseNum(fineRaw);
                if (fine == null || fine < 0) {
                  setS(() => error = '罚款请输入不小于 0 的数字');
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
    final id = (vehicle['id'] ?? '').toString();
    final row = <String, dynamic>{
      ...?existing,
      if (existing?['id'] != null) 'id': existing!['id'],
      'vehicle_id': id,
      'vehicle_name': (vehicle['name'] ?? '').toString().trim(),
      'plate_no': (vehicle['plate_no'] ?? '').toString().trim(),
      'occurred_at': '${date.trim()}T${time.trim()}:00',
      'location': locationCtrl.text.trim(),
      'reason': reasonCtrl.text.trim(),
      'points': int.tryParse(pointsCtrl.text.trim()) ?? 0,
      'fine': plannerParseNum(fineCtrl.text) ?? 0,
      'handled': handled,
      'source': kViolationSourceManual,
      'recorded_at': DateTime.now().toIso8601String(),
    };
    if (existing == null) {
      await _pop.add(PopulationStore.collectionVehicleViolations, row);
      if (mounted) plannerSnack(context, '已手工登记违章');
    } else {
      await _pop.update(
        PopulationStore.collectionVehicleViolations,
        (existing['id'] ?? '').toString(),
        row,
      );
      if (mounted) plannerSnack(context, '已保存违章修改');
    }
  }

  Future<void> _toggleViolationHandled(Map<String, dynamic> row) async {
    await _pop.update(
      PopulationStore.collectionVehicleViolations,
      (row['id'] ?? '').toString(),
      <String, dynamic>{...row, 'handled': !violationHandled(row)},
    );
    if (mounted) {
      plannerSnack(context, violationHandled(row) ? '已标记未处理' : '已标记已处理');
    }
  }

  Future<void> _deleteViolation(Map<String, dynamic> row) async {
    final ok = await plannerConfirm(
      context,
      title: '删除违章记录',
      message: '确定删除这条手工登记的违章吗？',
    );
    if (!ok) return;
    await _pop.remove(
      PopulationStore.collectionVehicleViolations,
      (row['id'] ?? '').toString(),
    );
    if (mounted) plannerSnack(context, '已删除违章记录');
  }

  String? _restrictionPresetOf(String vehicleId) {
    if (vehicleId.isEmpty) return null;
    final pref = _pop.pref('vehicle_restriction_$vehicleId');
    final id = (pref?['preset'] ?? '').toString().trim();
    return id.isEmpty ? null : id;
  }

  Future<void> _pickRestrictionCity(Map<String, dynamic> v) async {
    final id = (v['id'] ?? '').toString();
    if (id.isEmpty) return;
    final current = _restrictionPresetOf(id) ?? detectCityPresetFromPlate((v['plate_no'] ?? '').toString());
    final chosen = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
              child: Text(
                '选择限行城市规则',
                style: TextStyle(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: Theme.of(ctx).colorScheme.onSurface,
                ),
              ),
            ),
            for (final p in kTrafficCityPresets)
              ListTile(
                leading: Icon(
                  p.id == current ? Icons.radio_button_checked : Icons.radio_button_off,
                  size: 20,
                  color: p.id == current ? Theme.of(ctx).colorScheme.primary : null,
                ),
                title: Text(p.label, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(
                  p.windowLabel.isEmpty ? p.note : '${p.windowLabel}${p.note.isEmpty ? '' : ' · ${p.note}'}',
                  style: const TextStyle(fontSize: 12),
                ),
                onTap: () => Navigator.pop(ctx, p.id),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (chosen == null) return;
    await _pop.setPref('vehicle_restriction_$id', <String, dynamic>{'preset': chosen});
    if (mounted) plannerSnack(context, '已切换限行规则：${trafficCityPresetById(chosen).label}');
  }

  Future<void> _open12123() async {
    final uri = Uri.parse('https://gab.122.gov.cn/');
    var ok = false;
    try {
      ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      ok = false;
    }
    if (!ok && mounted) plannerSnack(context, '无法打开交管 12123，请直接打开对应 App 查询', error: true);
  }

  Future<void> _openHandover(Map<String, dynamic> v) async {
    final id = (v['id'] ?? '').toString();
    final due = [
      (v['insurance_expiry'] ?? '').toString().trim(),
      (v['inspection_expiry'] ?? '').toString().trim(),
      (v['etc_expiry'] ?? '').toString().trim(),
    ].firstWhere((e) => e.isNotEmpty, orElse: () => '');
    final ok = await showHandoverEditor(
      context,
      store: _pop,
      targetType: kHandoverTypeVehicle,
      targetId: id,
      title: '${(v['name'] ?? '车辆').toString()}到期交接',
      dueDate: due,
    );
    if (ok && mounted) plannerSnack(context, '已保存车辆交接备注');
  }

  Future<void> _openForm({Map<String, dynamic>? existing}) async {
    final nameCtrl = TextEditingController(text: (existing?['name'] ?? '').toString());
    final plateCtrl = TextEditingController(text: (existing?['plate_no'] ?? '').toString());
    final nextKmCtrl = TextEditingController(
      text: existing?['maintenance_next_km']?.toString() ?? '',
    );
    final currentKmCtrl = TextEditingController(
      text: existing?['current_km']?.toString() ?? '',
    );
    final violationsCtrl = TextEditingController(
      text: (existing?['violations_notes'] ?? '').toString(),
    );
    final notesCtrl = TextEditingController(text: (existing?['notes'] ?? '').toString());
    String purchaseDate = (existing?['purchase_date'] ?? '').toString().trim();
    String insuranceExpiry = (existing?['insurance_expiry'] ?? '').toString().trim();
    String inspectionExpiry = (existing?['inspection_expiry'] ?? '').toString().trim();
    String etcExpiry = (existing?['etc_expiry'] ?? '').toString().trim();
    String maintenanceDate = (existing?['maintenance_next_date'] ?? '').toString().trim();
    var error = '';

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? '新增车辆' : '编辑车辆'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const ValueKey('vehicle-form-name'),
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '车辆名称（如 小汽车）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('vehicle-form-plate'),
                  controller: plateCtrl,
                  decoration: const InputDecoration(labelText: '车牌号（选填）'),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('vehicle-form-purchase-date'),
                  label: '购车日期（选填）',
                  value: purchaseDate.isEmpty ? null : purchaseDate,
                  onChanged: (v) => setS(() => purchaseDate = v ?? ''),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('vehicle-form-insurance-expiry'),
                  label: '保险到期日',
                  value: insuranceExpiry.isEmpty ? null : insuranceExpiry,
                  onChanged: (v) => setS(() => insuranceExpiry = v ?? ''),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('vehicle-form-inspection-expiry'),
                  label: '年检到期日',
                  value: inspectionExpiry.isEmpty ? null : inspectionExpiry,
                  onChanged: (v) => setS(() => inspectionExpiry = v ?? ''),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('vehicle-form-etc-expiry'),
                  label: 'ETC 到期/续费日（选填）',
                  value: etcExpiry.isEmpty ? null : etcExpiry,
                  onChanged: (v) => setS(() => etcExpiry = v ?? ''),
                ),
                const SizedBox(height: 10),
                AppDatePickerField(
                  key: const ValueKey('vehicle-form-maintenance-date'),
                  label: '下次保养日期（选填）',
                  value: maintenanceDate.isEmpty ? null : maintenanceDate,
                  onChanged: (v) => setS(() => maintenanceDate = v ?? ''),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('vehicle-form-current-km'),
                        controller: currentKmCtrl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: '当前里程（km）'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('vehicle-form-next-km'),
                        controller: nextKmCtrl,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: '下次保养里程（km）'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('vehicle-form-violations'),
                  controller: violationsCtrl,
                  decoration: const InputDecoration(labelText: '违章记录（选填）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('vehicle-form-notes'),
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
              key: const ValueKey('vehicle-form-save'),
              onPressed: () {
                if (nameCtrl.text.trim().isEmpty) {
                  setS(() => error = '请填写车辆名称');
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
      'id': id.isEmpty ? 'vehicle-${DateTime.now().microsecondsSinceEpoch}' : id,
      'name': nameCtrl.text.trim(),
      'plate_no': plateCtrl.text.trim(),
      'purchase_date': purchaseDate.trim().isEmpty ? null : purchaseDate.trim(),
      'insurance_expiry': insuranceExpiry.trim().isEmpty ? null : insuranceExpiry.trim(),
      'inspection_expiry': inspectionExpiry.trim().isEmpty ? null : inspectionExpiry.trim(),
      'etc_expiry': etcExpiry.trim().isEmpty ? null : etcExpiry.trim(),
      'maintenance_next_km': int.tryParse(nextKmCtrl.text.trim()),
      'maintenance_next_date': maintenanceDate.trim().isEmpty ? null : maintenanceDate.trim(),
      'current_km': int.tryParse(currentKmCtrl.text.trim()) ?? 0,
      'violations_notes': violationsCtrl.text.trim(),
      'notes': notesCtrl.text.trim(),
    };
    await _saveRow(row, existing == null ? '已添加车辆' : '已保存修改');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      key: const ValueKey('vehicles-page'),
      appBar: AppBar(title: const Text('车辆全生命周期'),actions:[IconButton(tooltip:'当地油价',icon:const Icon(Icons.local_gas_station_outlined,size:21),onPressed:()=>showOilPriceDetailSheet(context,widget.state)),]),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('vehicle-add'),
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add),
        label: const Text('新增车辆'),
      ),
      body: AnimatedBuilder(
        animation: Listenable.merge(<Listenable>[widget.state, _svc, _pop]),
        builder: (context, _) {
          final vehicles = _svc.items(_path);
          final alerts = vehicleAlerts(vehicles);
          final violations =
              _pop.items(PopulationStore.collectionVehicleViolations);
          return ListView(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
            children: [
              Card(
                key: const ValueKey('vehicles-summary'),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '共 ${vehicles.length} 辆车 · 需留意 ${alerts.length} 项 · 手工违章 ${violations.length} 条',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: cs.onSurface),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '自动识别车牌尾号与绿牌免限行，周末及法定节假日豁免；保养/年检提前 30 天提醒',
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
                  key: const ValueKey('vehicle-alerts'),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < alerts.length; i++)
                          PlannerAlertRow(
                            key: ValueKey('vehicle-alert-${alerts[i].vehicle['id'] ?? i}-${alerts[i].kind}'),
                            icon: Icons.directions_car_outlined,
                            color: (alerts[i].daysLeft ?? 0) < 0 ? cs.error : cs.primary,
                            text: alerts[i].message,
                          ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              if (vehicles.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 40),
                  child: Center(
                    child: Text(
                      '还没有车辆记录，点右下角添加保险/年检/保养信息',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                ),
              for (final v in vehicles) _buildCard(cs, v, violations),
              const SizedBox(height: 8),
              const PlannerNote('保养、保险、年检、ETC 与手工违章登记集中在一张车里，避免漏检与罚款；交接给家人清单保存在本机。'),
            ],
          );
        },
      ),
    );
  }

  Widget _violationRow(
    ColorScheme cs,
    Map<String, dynamic> v,
    Map<String, dynamic> row,
  ) {
    final vid = (row['id'] ?? '').toString();
    final handled = violationHandled(row);
    final summary = violationSummary(row);
    return Container(
      key: ValueKey('vehicle-violation-$vid'),
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.fromLTRB(8, 6, 4, 2),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Container(
                key: ValueKey('vehicle-violation-status-$vid'),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: handled
                      ? cs.primaryContainer.withValues(alpha: 0.7)
                      : cs.errorContainer.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  violationHandledLabel(row),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: handled ? cs.onPrimaryContainer : cs.onErrorContainer,
                  ),
                ),
              ),
              Text(
                summary.isEmpty ? '未填写违章详情' : summary,
                style: const TextStyle(fontSize: 12.5),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            manualViolationRecordedLabel(row),
            key: ValueKey('vehicle-violation-recorded-$vid'),
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
          Wrap(
            spacing: 2,
            children: [
              TextButton(
                key: ValueKey('vehicle-violation-toggle-$vid'),
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: () => _toggleViolationHandled(row),
                child: Text(handled ? '标记未处理' : '标记已处理'),
              ),
              TextButton(
                key: ValueKey('vehicle-violation-edit-$vid'),
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: () => _openViolationForm(vehicle: v, existing: row),
                child: const Text('编辑'),
              ),
              TextButton(
                key: ValueKey('vehicle-violation-delete-$vid'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: cs.error,
                ),
                onPressed: () => _deleteViolation(row),
                child: const Text('删除'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCard(
    ColorScheme cs,
    Map<String, dynamic> v,
    List<Map<String, dynamic>> allViolations,
  ) {
    final id = (v['id'] ?? '').toString();
    final plate = (v['plate_no'] ?? '').toString().trim();
    final buying = (v['purchase_date'] ?? '').toString().trim();
    final insurance = (v['insurance_expiry'] ?? '').toString().trim();
    final inspection = (v['inspection_expiry'] ?? '').toString().trim();
    final etc = (v['etc_expiry'] ?? '').toString().trim();
    final maintDate = (v['maintenance_next_date'] ?? '').toString().trim();
    final currentKm = (v['current_km'] as num?)?.toInt() ?? 0;
    final nextKm = (v['maintenance_next_km'] as num?)?.toInt();
    final violations = (v['violations_notes'] ?? '').toString().trim();
    final notes = (v['notes'] ?? '').toString().trim();
    final now = DateTime.now();
    final manualViolations = allViolations
        .where((x) => (x['vehicle_id'] ?? '').toString() == id)
        .toList(growable: false);
    final handover = handoverNoteFor(
      _pop,
      targetType: kHandoverTypeVehicle,
      targetId: id,
    );
    final restriction = evaluateVehicleRestriction(
      v,
      now,
      presetOverride: _restrictionPresetOf(id),
    );
    return Card(
      key: ValueKey('vehicle-card-$id'),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${(v['name'] ?? '车辆').toString()}${plate.isEmpty ? '' : ' · $plate'}',
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  '$currentKm km',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: cs.primary),
                ),
              ],
            ),
            const SizedBox(height: 6),
            InkWell(
              key: ValueKey('vehicle-restriction-$id'),
              borderRadius: BorderRadius.circular(10),
              onTap: () => _pickRestrictionCity(v),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: restriction.shouldAlert
                      ? cs.errorContainer.withValues(alpha: 0.72)
                      : cs.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Icon(
                      restriction.shouldAlert
                          ? Icons.warning_amber_rounded
                          : (restriction.isEv ? Icons.eco_outlined : Icons.directions_car_filled_outlined),
                      size: 16,
                      color: restriction.shouldAlert ? cs.onErrorContainer : cs.primary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '${restriction.statusLabel} ·${restriction.detailLabel}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: restriction.shouldAlert ? FontWeight.w700 : FontWeight.w500,
                          color: restriction.shouldAlert ? cs.onErrorContainer : cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, size: 16, color: cs.onSurfaceVariant),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 10,
              runSpacing: 3,
              children: [
                if (buying.isNotEmpty)
                  Text('购车 $buying', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (insurance.isNotEmpty)
                  Text('保险 $insurance', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (inspection.isNotEmpty)
                  Text('年检 $inspection', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (etc.isNotEmpty)
                  Text('ETC $etc', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (maintDate.isNotEmpty)
                  Text('保养 $maintDate', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                if (nextKm != null && nextKm > 0)
                  Text(
                    '下次保养 ${nextKm}km${nextKm - currentKm <= 1000 ? '（剩 ${nextKm - currentKm} km）' : ''}',
                    style: TextStyle(
                      fontSize: 12,
                      color: nextKm - currentKm <= 1000 ? cs.error : cs.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            if (violations.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('违章：$violations', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            if (notes.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(notes, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '违章记录（手工登记）',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton.icon(
                  key: ValueKey('vehicle-12123-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: _open12123,
                  icon: const Icon(Icons.open_in_new_rounded, size: 14),
                  label: const Text('查违章'),
                ),
                TextButton(
                  key: ValueKey('vehicle-violation-add-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openViolationForm(vehicle: v),
                  child: const Text('登记违章'),
                ),
              ],
            ),
            if (manualViolations.isEmpty)
              Text(
                '暂无手工登记的违章（未配置授权查询源，仅显示手工记录）',
                key: ValueKey('vehicle-violation-empty-$id'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              )
            else
              for (final row in manualViolations) _violationRow(cs, v, row),
            if (handover != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '交接给家人：${handoverDueLabel(handover, now)} · ${handoverChecklistSummary(handover)}',
                  key: ValueKey('vehicle-handover-status-$id'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            Wrap(
              spacing: 2,
              children: [
                TextButton(
                  key: ValueKey('vehicle-km-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _updateKm(v),
                  child: const Text('更新里程'),
                ),
                TextButton(
                  key: ValueKey('vehicle-handover-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openHandover(v),
                  child: const Text('交接给家人'),
                ),
                TextButton(
                  key: ValueKey('vehicle-edit-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _openForm(existing: v),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('vehicle-delete-$id'),
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: () => _deleteVehicle(v),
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
