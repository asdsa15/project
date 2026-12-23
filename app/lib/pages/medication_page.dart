import 'package:flutter/material.dart';
import 'health_page.dart';

import '../services/api_client.dart';
import '../services/app_state.dart';
import '../utils/medication_insights.dart';

/// LifeOS v1.6 服药打卡依从性 + 余药续方提醒页面。
///
/// - 数据优先走服务端 `GET /api/medication-insights`（打卡/撤销/续方走专用路由）；
/// - 服务端不可用（未配置、网络错误、5xx）时回退离线 AppState / 本地缓存计算，并在顶部
///   明确提示「离线模式」：打卡写回旧版 taken_slots_json / last_taken_date，补药写回
///   stock_qty，均进入 AppState outbox，联网后自动同步；
/// - [embedded] 为 true 时由 [PersonalExtrasPage] 的第 4 个分段承载：不建 Scaffold/AppBar，
///   「新增药物」入口以悬浮按钮叠在内容右下角。
class MedicationPage extends StatefulWidget {
  final AppState state;
  final bool embedded;

  const MedicationPage({super.key, required this.state, this.embedded = false});

  @override
  State<MedicationPage> createState() => _MedicationPageState();
}

class _MedicationPageState extends State<MedicationPage> {
  MedicationInsightsPayload? _payload;
  bool _loading = true;
  bool _offline = false;
  String? _notice;

  /// 进行中的操作 key：`take|medId|slot` / `undo|medId|slot` / `refill|medId`。
  final Set<String> _busy = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  // ───────────────────────── 数据加载 / 降级 ─────────────────────────

  MedicationInsightsPayload _offlinePayload() {
    final clock = beijingClock();
    return buildMedicationInsights(
      widget.state.medications,
      const <Map<String, dynamic>>[],
      today: clock.date,
      nowMinutes: clock.minutes,
      actualToday: clock.date,
    );
  }

  String _failureText(Object e) {
    if (e is ApiException) {
      if (e.statusCode == 401 || e.statusCode == 403) return '登录状态失效（HTTP ${e.statusCode}）';
      return '服务端暂不可用（HTTP ${e.statusCode}）';
    }
    return '网络不可用';
  }

  /// 优先服务端；失败回退离线并保留提示。
  Future<void> _load() async {
    final state = widget.state;
    if (state.isConfigured) {
      try {
        final res = await state.client.getMedicationInsights();
        final payload = MedicationInsightsPayload.fromJson(res);
        if (!mounted) return;
        setState(() {
          _payload = payload;
          _offline = false;
          _notice = null;
          _loading = false;
        });
        return;
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _payload = _offlinePayload();
          _offline = true;
          _notice = _failureText(e);
          _loading = false;
        });
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _payload = _offlinePayload();
      _offline = false;
      _notice = null;
      _loading = false;
    });
  }

  Future<void> _refreshAfterServerWrite() async {
    try {
      await widget.state.syncResource('medications');
    } catch (_) {
      // 写后刷新缓存失败不影响主流程。
    }
  }

  void _snack(String msg, {bool error = false}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final scheme = Theme.of(context).colorScheme;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: error ? scheme.error : null,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 3),
      ),
    );
  }

  String _unitSpace(StockInsight s) => s.stockUnit.isEmpty ? '' : ' ${s.stockUnit}';

  // ───────────────────────── 打卡 / 撤销 ─────────────────────────

  Future<void> _take(MedicationInsight med, SlotInsight slot) async {
    final key = 'take|${med.id}|${slot.slot}';
    if (_busy.contains(key)) return;
    setState(() => _busy.add(key));
    final state = widget.state;
    try {
      if (state.isConfigured) {
        try {
          final res = await state.client.takeMedicationSlot(med.id, date: med.today.date, slot: slot.slot);
          if (!mounted) return;
          final dup = res['duplicate'] == true;
          await _load();
          await _refreshAfterServerWrite();
          _snack(dup ? '${slot.slot} 已打过卡，未重复计数' : '已记录 ${slot.slot} 服药');
          return;
        } on ApiException catch (e) {
          if (e.statusCode == 400 || e.statusCode == 403 || e.statusCode == 404 || e.statusCode == 409) {
            // 业务拒绝：明确告知，不落离线。
            _snack('打卡失败：${e.message}', error: true);
            await _load();
            return;
          }
          // 401 / 5xx 等：继续走离线降级。
        } catch (_) {
          // 网络异常：回退离线。
        }
      }
      await _offlineTake(med, slot);
    } finally {
      if (mounted) setState(() => _busy.remove(key));
    }
  }

  Future<void> _undo(MedicationInsight med, SlotInsight slot) async {
    final key = 'undo|${med.id}|${slot.slot}';
    if (_busy.contains(key)) return;
    setState(() => _busy.add(key));
    final state = widget.state;
    try {
      if (state.isConfigured) {
        try {
          final res = await state.client.undoTakenMedicationSlot(med.id, date: med.today.date, slot: slot.slot);
          if (!mounted) return;
          final removed = res['removed'] == true;
          await _load();
          await _refreshAfterServerWrite();
          _snack(removed ? '已撤销 ${slot.slot} 打卡' : '${slot.slot} 本来就没有有效打卡，未做改动');
          return;
        } on ApiException catch (e) {
          if (e.statusCode == 400 || e.statusCode == 403 || e.statusCode == 404 || e.statusCode == 409) {
            _snack('撤销失败：${e.message}', error: true);
            await _load();
            return;
          }
        } catch (_) {
          // 网络异常：回退离线。
        }
      }
      await _offlineToggle(med, slot, taken: false);
    } finally {
      if (mounted) setState(() => _busy.remove(key));
    }
  }

  Future<void> _offlineTake(MedicationInsight med, SlotInsight slot) {
    return _offlineToggle(med, slot, taken: true, failedOnServer: true);
  }

  Future<void> _offlineToggle(
    MedicationInsight med,
    SlotInsight slot, {
    required bool taken,
    bool failedOnServer = false,
  }) async {
    final state = widget.state;
    final raw = findRawMedication(state.medications, med.id);
    if (raw == null) {
      _snack('本地缓存里没有找到该药物，无法离线记录', error: true);
      return;
    }
    final fields = legacyToggleFields(raw, slot: slot.slot, date: med.today.date, taken: taken);
    await state.updateMedicationLegacyFields(
      med.id,
      takenSlotsJson: fields['taken_slots_json'] ?? '{}',
      lastTakenDate: fields['last_taken_date'] ?? '',
    );
    if (!mounted) return;
    setState(() {
      _payload = _offlinePayload();
      if (failedOnServer || _offline) {
        _offline = true;
        _notice = '服务端暂不可用，已切换为离线记录';
      }
    });
    _snack(taken ? '已离线记录 ${slot.slot} 服药，联网后会自动同步' : '已离线撤销 ${slot.slot} 打卡，联网后会自动同步');
  }

  // ───────────────────────── 补药 ─────────────────────────

  Future<void> _refill(MedicationInsight med) async {
    final qty = await showDialog<double>(context: context, builder: (_) => _RefillDialog(med: med));
    if (qty == null || !mounted) return;
    final key = 'refill|${med.id}';
    if (_busy.contains(key)) return;
    setState(() => _busy.add(key));
    final state = widget.state;
    try {
      if (state.isConfigured) {
        try {
          final res = await state.client.refillMedication(med.id, addQty: qty);
          if (!mounted) return;
          await _load();
          await _refreshAfterServerWrite();
          final now = toFiniteNumber(res['stock_qty']);
          _snack('已补充 ${_fmtQty(qty)}${_unitSpace(med.stock)}，当前余量 ${now == null ? '—' : _fmtQty(now)}${_unitSpace(med.stock)}');
          return;
        } on ApiException catch (e) {
          if (e.statusCode == 400 || e.statusCode == 403 || e.statusCode == 404 || e.statusCode == 409) {
            _snack('补药失败：${e.message}', error: true);
            return;
          }
        } catch (_) {
          // 网络异常：回退离线。
        }
      }
      await _offlineRefill(med, qty);
    } finally {
      if (mounted) setState(() => _busy.remove(key));
    }
  }

  Future<void> _offlineRefill(MedicationInsight med, double qty) async {
    final state = widget.state;
    final raw = findRawMedication(state.medications, med.id);
    if (raw == null) {
      _snack('本地缓存里没有找到该药物，无法离线补药', error: true);
      return;
    }
    final next = nextStockQty(raw['stock_qty'], qty);
    if (!next.ok) {
      _snack('补药失败：补充后余量不能超过 ${kMaxStockQty.toStringAsFixed(0)}', error: true);
      return;
    }
    await state.updateMedicationStock(med.id, next.stockQty);
    if (!mounted) return;
    final unit = _unitSpace(med.stock);
    setState(() {
      _payload = _offlinePayload();
      _offline = true;
      _notice = '服务端暂不可用，已切换为离线记录';
    });
    _snack('已离线补充 ${_fmtQty(qty)}$unit，当前余量 ${_fmtQty(next.stockQty)}$unit（联网后自动同步）');
  }

  // ───────────────────────── 新增药物 ─────────────────────────

  Future<void> _addMedication() async {
    final draft = await showDialog<MedicationDraft>(context: context, builder: (_) => const _AddMedicationDialog());
    if (draft == null || !mounted) return;
    final state = widget.state;
    await state.addMedicationV16(
      personName: draft.personName,
      medName: draft.medName,
      dosage: draft.dosage,
      scheduleTime: draft.scheduleTime,
      stockQty: draft.stockQty,
      stockUnit: draft.stockUnit,
      dosePerTake: draft.dosePerTake,
      refillRemindDays: draft.refillRemindDays,
      refillRemind: draft.refillRemind,
    );
    if (state.isConfigured) {
      try {
        await state.flushOutbox(includeFailed: false);
      } catch (_) {
        // 离线：留在 outbox 等下次自动补发。
      }
    }
    if (!mounted) return;
    await _load();
    if (!mounted) return;
    final name = draft.medName.trim();
    final inPayload = _payload?.medications.any((m) => m.medName == name) ?? false;
    if (_offline) {
      _snack('已保存到本机（离线）：「$name」，联网后会自动同步');
    } else if (inPayload) {
      _snack('已添加「$name」');
    } else {
      _snack('已保存到本机，但服务端尚未同步，请稍后刷新重试', error: true);
    }
  }

  Widget _addButton() {
    return FloatingActionButton.extended(
      onPressed: _addMedication,
      icon: const Icon(Icons.add),
      label: const Text('新增药物'),
    );
  }

  // ───────────────────────── 构建 ─────────────────────────

  @override
  Widget build(BuildContext context) {
    final payload = _payload;
    if (payload == null || (_loading && payload.medications.isEmpty && _offline == false && _notice == null)) {
      final loading = const Center(child: CircularProgressIndicator());
      if (widget.embedded) return loading;
      return Scaffold(appBar: AppBar(title: const Text('服药打卡'),actions:[IconButton(tooltip:'健康数据',icon:const Icon(Icons.monitor_heart_outlined,size:21),onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>HealthPage(state:widget.state)))),]), body: loading);
    }
    final scheme = Theme.of(context).colorScheme;
    final content = RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 96),
        children: <Widget>[
          if (_offline)
            _OfflineBanner(
              text: '离线模式 · ${_notice ?? '服务端不可用'}：当前使用本机缓存计算，打卡与补药只保存在本机，联网后会自动同步。',
            ),
          _SummaryCard(payload: payload),
          if (payload.medications.isEmpty)
            _EmptyCard(onAdd: _addMedication)
          else
            for (final med in payload.medications)
              _MedicationCard(
                med: med,
                busySlots: _busy.where((k) => k.startsWith('take|${med.id}|') || k.startsWith('undo|${med.id}|')).map((k) => k.split('|').last).toSet(),
                refillBusy: _busy.contains('refill|${med.id}'),
                onTake: (slot) => _take(med, slot),
                onUndo: (slot) => _undo(med, slot),
                onRefill: () => _refill(med),
              ),
          const SizedBox(height: 6),
          Text(
            '口径：依从率 = 已服次数 ÷ 应服次数（每日时段数 × 周期内自创建日起的天数，北京时间）；'
            '连续天数 = 全天所有时段都打卡的连续天数（今天尚未完成不打断）；'
            '剩余天数 = 余量 ÷（每日时段数 × 每次消耗）。',
            style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.outline, height: 1.4),
          ),
        ],
      ),
    );
    if (widget.embedded) {
      return Stack(
        children: <Widget>[
          Positioned.fill(child: content),
          Positioned(right: 16, bottom: 16, child: _addButton()),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('服药打卡')),
      body: content,
      floatingActionButton: _addButton(),
    );
  }
}

// ───────────────────────── 展示格式化 ─────────────────────────

String _fmtQty(double v) {
  if (!v.isFinite) return '—';
  if (v == v.roundToDouble() && v.abs() < 1e15) return v.toStringAsFixed(0);
  final s = v.toStringAsFixed(3);
  return s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
}

String _stockPillText(StockInsight s) {
  final days = s.remainingDays == null ? '—' : _fmtQty(s.remainingDays!);
  String base;
  switch (s.status) {
    case 'empty':
      base = '已空 · 需补药';
      break;
    case 'low':
      base = '余药不足 · 约剩 $days 天';
      break;
    case 'ok':
      base = '余药约剩 $days 天';
      break;
    default:
      base = '余量未知 · 无法估算';
  }
  if (!s.refillRemind && (s.isLow || s.isEmpty)) return '$base · 提醒已关';
  return base;
}

Color _stockPillColor(StockInsight s, ColorScheme scheme) {
  if (s.alert) return s.isEmpty ? scheme.error : Colors.orange.shade800;
  if (s.isOk) return Colors.green.shade700;
  return scheme.outline;
}

IconData _stockPillIcon(StockInsight s) {
  if (s.alert) return Icons.notification_important_outlined;
  if (s.isUnknown) return Icons.help_outline;
  return Icons.inventory_2_outlined;
}

String _medSubtitle(MedicationInsight med) {
  final parts = <String>[];
  if (med.personName.trim().isNotEmpty) parts.add(med.personName.trim());
  if (med.dosage.trim().isNotEmpty) parts.add(med.dosage.trim());
  parts.add('每日 ${med.today.due > 0 ? med.today.due : med.schedule.length} 次');
  return parts.join(' · ');
}

String _refillHint(MedicationInsight med) {
  final s = med.stock;
  final unit = s.stockUnit.isEmpty ? '' : ' ${s.stockUnit}';
  final qty = s.stockQty == null ? '未知' : '${_fmtQty(s.stockQty!)}$unit';
  final daily = s.dailyUsage == null ? '—' : '${_fmtQty(s.dailyUsage!)}$unit';
  final remind = s.refillRemind ? '提前 ${s.refillRemindDays} 天提醒' : '余药提醒已关闭';
  return '当前余量 $qty · 每日约用 $daily（每次 ${_fmtQty(s.dosePerTake)}）· $remind';
}

// ───────────────────────── 小组件 ─────────────────────────

class _OfflineBanner extends StatelessWidget {
  final String text;
  const _OfflineBanner({required this.text});

  @override
  Widget build(BuildContext context) {
    final color = Colors.orange.shade800;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.orange.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.orange.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(padding: const EdgeInsets.only(top: 1), child: Icon(Icons.cloud_off_outlined, size: 16, color: color)),
          const SizedBox(width: 6),
          Expanded(child: Text(text, style: TextStyle(fontSize: 12, height: 1.35, color: Colors.orange.shade900))),
        ],
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  final String text;
  final Color color;
  final IconData? icon;

  const _Pill({required this.text, required this.color, this.icon});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.40)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (icon != null) ...<Widget>[Icon(icon, size: 13, color: color), const SizedBox(width: 3)],
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color),
            ),
          ),
        ],
      ),
    );
  }
}

class _Metric extends StatelessWidget {
  final String value;
  final String label;
  final String hint;

  const _Metric({required this.value, required this.label, required this.hint});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700, color: scheme.primary),
        ),
        const SizedBox(height: 2),
        Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600)),
        Text(hint, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: textTheme.labelSmall?.copyWith(color: scheme.outline)),
      ],
    );
  }
}

class _SummaryCard extends StatelessWidget {
  final MedicationInsightsPayload payload;
  const _SummaryCard({required this.payload});

  @override
  Widget build(BuildContext context) {
    final s = payload.summary;
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.medication_outlined, size: 18, color: scheme.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('${payload.today} · 今日服药进度', maxLines: 1, overflow: TextOverflow.ellipsis, style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                ),
                if (s.needsRefill > 0) ...<Widget>[
                  const SizedBox(width: 6),
                  _Pill(text: '需补药 ${s.needsRefill}', color: Colors.orange.shade800, icon: Icons.notification_important_outlined),
                ],
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Expanded(child: _Metric(value: s.completionPercentText, label: '今日完成度', hint: '${s.takenToday}/${s.dueToday} 次')),
                Expanded(child: _Metric(value: s.adherence7d.percentText, label: '7天依从率', hint: '${s.adherence7d.taken}/${s.adherence7d.expected} 次')),
                Expanded(child: _Metric(value: '${s.streakMax} 天', label: '最长连续', hint: '打卡')),
              ],
            ),
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                minHeight: 6,
                value: (s.completionRate ?? 0).clamp(0.0, 1.0),
                backgroundColor: scheme.surfaceContainerHighest,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 10,
              runSpacing: 2,
              children: <Widget>[
                Text('应服 ${s.dueToday}', style: textTheme.labelMedium),
                Text('已服 ${s.takenToday}', style: textTheme.labelMedium?.copyWith(color: Colors.green.shade700)),
                Text('待服 ${s.pendingToday}', style: textTheme.labelMedium?.copyWith(color: scheme.primary)),
                Text('漏服 ${s.missedToday}', style: textTheme.labelMedium?.copyWith(color: scheme.error)),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '完成全部时段的药物 ${s.completedToday}/${s.medications} 种 · 30天依从率 ${s.adherence30d.percentText}（${s.adherence30d.taken}/${s.adherence30d.expected} 次）',
              style: textTheme.bodySmall?.copyWith(color: scheme.outline),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyCard extends StatelessWidget {
  final VoidCallback onAdd;
  const _EmptyCard({required this.onAdd});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 26, 16, 24),
        child: Column(
          children: <Widget>[
            Icon(Icons.medication_liquid_outlined, size: 40, color: scheme.outline),
            const SizedBox(height: 8),
            Text('还没有在服药物', style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(
              '点击「新增药物」记录药名、服药时间与余量，即可按时打卡并收到续方提醒。',
              textAlign: TextAlign.center,
              style: textTheme.bodySmall?.copyWith(color: scheme.outline),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(onPressed: onAdd, icon: const Icon(Icons.add), label: const Text('新增药物')),
          ],
        ),
      ),
    );
  }
}

class _MedicationCard extends StatelessWidget {
  final MedicationInsight med;
  final Set<String> busySlots;
  final bool refillBusy;
  final void Function(SlotInsight slot) onTake;
  final void Function(SlotInsight slot) onUndo;
  final VoidCallback onRefill;

  const _MedicationCard({
    required this.med,
    required this.busySlots,
    required this.refillBusy,
    required this.onTake,
    required this.onUndo,
    required this.onRefill,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final stock = med.stock;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        med.medName.trim().isEmpty ? '（未命名药物）' : med.medName.trim(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 2),
                      Text(_medSubtitle(med), maxLines: 2, overflow: TextOverflow.ellipsis, style: textTheme.bodySmall?.copyWith(color: scheme.outline)),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                _Pill(text: _stockPillText(stock), color: _stockPillColor(stock, scheme), icon: _stockPillIcon(stock)),
              ],
            ),
            const SizedBox(height: 8),
            if (med.today.slots.isEmpty)
              Text('当前没有可执行的服药时段', style: textTheme.bodySmall?.copyWith(color: scheme.outline))
            else
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  for (final slot in med.today.slots) _buildSlotChip(context, slot),
                ],
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 12,
              runSpacing: 2,
              children: <Widget>[
                Text(
                  '7天依从率 ${med.adherence7d.percentText}（${med.adherence7d.taken}/${med.adherence7d.expected}）· 30天 ${med.adherence30d.percentText}',
                  style: textTheme.bodySmall,
                ),
                Text('连续打卡 ${med.streak} 天', style: textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600)),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    _refillHint(med),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.labelSmall?.copyWith(color: scheme.outline),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: refillBusy ? null : onRefill,
                  icon: refillBusy
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.add_shopping_cart, size: 16),
                  label: const Text('补药'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSlotChip(BuildContext context, SlotInsight slot) {
    final scheme = Theme.of(context).colorScheme;
    final busy = busySlots.contains(slot.slot);
    final Color color;
    final IconData icon;
    final String label;
    final VoidCallback? onTap;
    if (slot.isTaken) {
      color = Colors.green.shade700;
      icon = Icons.check_circle;
      label = '${slot.slot} 已服';
      onTap = busy ? null : () => onUndo(slot);
    } else if (slot.isMissed) {
      color = scheme.error;
      icon = Icons.error_outline;
      label = '${slot.slot} 漏服 · 补打';
      onTap = busy ? null : () => onTake(slot);
    } else {
      color = scheme.primary;
      icon = Icons.radio_button_unchecked;
      label = '${slot.slot} 待服';
      onTap = busy ? null : () => onTake(slot);
    }
    return ActionChip(
      onPressed: onTap,
      avatar: busy
          ? SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: color))
          : Icon(icon, size: 16, color: color),
      label: Text(label, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: color)),
      backgroundColor: color.withValues(alpha: 0.08),
      side: BorderSide(color: color.withValues(alpha: 0.40)),
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      tooltip: slot.isTaken ? '点按撤销该时段打卡' : '点按标记该时段已服',
    );
  }
}

// ───────────────────────── 对话框 ─────────────────────────

/// 「新增药物」表单结果。
class MedicationDraft {
  final String personName;
  final String medName;
  final String dosage;
  final String scheduleTime;
  final double dosePerTake;
  final double? stockQty;
  final String stockUnit;
  final int refillRemindDays;
  final bool refillRemind;

  const MedicationDraft({
    required this.personName,
    required this.medName,
    required this.dosage,
    required this.scheduleTime,
    required this.dosePerTake,
    required this.stockQty,
    required this.stockUnit,
    required this.refillRemindDays,
    required this.refillRemind,
  });
}

class _AddMedicationDialog extends StatefulWidget {
  const _AddMedicationDialog();

  @override
  State<_AddMedicationDialog> createState() => _AddMedicationDialogState();
}

class _AddMedicationDialogState extends State<_AddMedicationDialog> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  final TextEditingController _personCtrl = TextEditingController(text: '我');
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _dosageCtrl = TextEditingController();
  final TextEditingController _scheduleCtrl = TextEditingController(text: '08:00');
  final TextEditingController _doseCtrl = TextEditingController(text: '1');
  final TextEditingController _stockCtrl = TextEditingController();
  final TextEditingController _unitCtrl = TextEditingController();
  final TextEditingController _daysCtrl = TextEditingController(text: '$kDefaultRefillRemindDays');
  bool _remind = true;

  @override
  void dispose() {
    _personCtrl.dispose();
    _nameCtrl.dispose();
    _dosageCtrl.dispose();
    _scheduleCtrl.dispose();
    _doseCtrl.dispose();
    _stockCtrl.dispose();
    _unitCtrl.dispose();
    _daysCtrl.dispose();
    super.dispose();
  }

  String? _validateSchedule(String? raw) {
    final text = (raw ?? '').trim();
    if (text.isEmpty) return '请填写服药时间，如 08:00, 20:00';
    final bad = invalidScheduleTokens(text);
    if (bad.isNotEmpty) return '无法识别：${bad.join('、')}（请用 24 小时制 HH:mm）';
    if (parseSchedule(text).isEmpty) return '至少填写一个有效时间（HH:mm）';
    return null;
  }

  String? _validateDose(String? raw) {
    final n = toFiniteNumber((raw ?? '').trim());
    if (n == null || n <= 0) return '每次消耗需为大于 0 的数字';
    if (n > kMaxAddQty) return '每次消耗不能超过 ${kMaxAddQty.toStringAsFixed(0)}';
    return null;
  }

  String? _validateStock(String? raw) {
    final text = (raw ?? '').trim();
    if (text.isEmpty) return null;
    final n = toFiniteNumber(text);
    if (n == null) return '库存需为数字（可留空表示未知）';
    if (n < 0) return '库存不能为负数';
    if (n > kMaxStockQty) return '库存不能超过 ${kMaxStockQty.toStringAsFixed(0)}';
    return null;
  }

  String? _validateDays(String? raw) {
    final n = int.tryParse((raw ?? '').trim());
    if (n == null) return '请输入整数天数（0–$kMaxRefillRemindDays）';
    if (n < 0 || n > kMaxRefillRemindDays) return '提醒天数范围 0–$kMaxRefillRemindDays';
    return null;
  }

  void _submit() {
    final form = _formKey.currentState;
    if (form == null || !form.validate()) return;
    final stockText = _stockCtrl.text.trim();
    final draft = MedicationDraft(
      personName: _personCtrl.text.trim().isEmpty ? '我' : _personCtrl.text.trim(),
      medName: _nameCtrl.text.trim(),
      dosage: _dosageCtrl.text.trim(),
      scheduleTime: _scheduleCtrl.text.trim(),
      dosePerTake: toFiniteNumber(_doseCtrl.text.trim()) ?? kDefaultDosePerTake,
      stockQty: stockText.isEmpty ? null : toFiniteNumber(stockText),
      stockUnit: _unitCtrl.text.trim(),
      refillRemindDays: int.tryParse(_daysCtrl.text.trim()) ?? kDefaultRefillRemindDays,
      refillRemind: _remind,
    );
    Navigator.of(context).pop(draft);
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Form(
            key: _formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(child: Text('新增药物', style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700))),
                    IconButton(onPressed: () => Navigator.of(context).pop(), icon: const Icon(Icons.close), tooltip: '关闭'),
                  ],
                ),
                const SizedBox(height: 4),
                _field(controller: _personCtrl, label: '服药人', hint: '如：我 / 爸爸', keyboardType: TextInputType.text),
                _field(controller: _nameCtrl, label: '药名 *', hint: '如：阿莫西林', validator: (v) => (v ?? '').trim().isEmpty ? '请填写药名' : null),
                _field(controller: _dosageCtrl, label: '剂量', hint: '如：0.5g × 1 粒（可留空）'),
                _field(
                  controller: _scheduleCtrl,
                  label: '服药时间 *',
                  hint: '如 08:00, 20:00',
                  helper: '多个时间用逗号或空格分隔，24 小时制 HH:mm',
                  keyboardType: TextInputType.datetime,
                  validator: _validateSchedule,
                ),
                _field(controller: _doseCtrl, label: '每次消耗 *', hint: '每次服药消耗的数量，如 1', keyboardType: const TextInputType.numberWithOptions(decimal: true), validator: _validateDose),
                _field(controller: _stockCtrl, label: '当前库存', hint: '留空表示未知', keyboardType: const TextInputType.numberWithOptions(decimal: true), validator: _validateStock),
                _field(controller: _unitCtrl, label: '单位', hint: '片 / 粒 / 盒（可留空）', validator: (v) => (v ?? '').trim().length > 24 ? '单位最多 24 个字符' : null),
                _field(controller: _daysCtrl, label: '提前提醒天数 *', hint: '0–$kMaxRefillRemindDays，默认 7', keyboardType: TextInputType.number, validator: _validateDays),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('余药不足 / 已空时提醒', style: TextStyle(fontSize: 14)),
                  value: _remind,
                  onChanged: (v) => setState(() => _remind = v),
                ),
                const SizedBox(height: 6),
                Row(
                  children: <Widget>[
                    Expanded(child: OutlinedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消'))),
                    const SizedBox(width: 10),
                    Expanded(child: FilledButton(onPressed: _submit, child: const Text('保存'))),
                  ],
                ),
                const SizedBox(height: 4),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    String? hint,
    String? helper,
    TextInputType? keyboardType,
    String? Function(String?)? validator,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: TextFormField(
        controller: controller,
        keyboardType: keyboardType ?? TextInputType.text,
        textInputAction: TextInputAction.next,
        validator: validator,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          helperText: helper,
          helperMaxLines: 2,
          isDense: true,
          border: const OutlineInputBorder(),
        ),
      ),
    );
  }
}

class _RefillDialog extends StatefulWidget {
  final MedicationInsight med;
  const _RefillDialog({required this.med});

  @override
  State<_RefillDialog> createState() => _RefillDialogState();
}

class _RefillDialogState extends State<_RefillDialog> {
  final TextEditingController _qtyCtrl = TextEditingController(text: '1');
  String? _error;

  @override
  void dispose() {
    _qtyCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _qtyCtrl.text.trim();
    final n = toFiniteNumber(text);
    String? error;
    double? value;
    if (n == null || n <= 0) {
      error = '请输入大于 0 的数字';
    } else if (n > kMaxAddQty) {
      error = '单次最多补充 ${kMaxAddQty.toStringAsFixed(0)}';
    } else {
      final parsed = parseAddQty(n);
      if (!parsed.ok) {
        error = parsed.code == 'add_qty_too_large' ? '单次最多补充 ${kMaxAddQty.toStringAsFixed(0)}' : '请输入大于 0 的数字（最多 3 位小数）';
      } else {
        final next = nextStockQty(widget.med.stockQty, parsed.addQty);
        if (!next.ok) {
          error = '补充后余量不能超过 ${kMaxStockQty.toStringAsFixed(0)}';
        } else {
          value = parsed.addQty;
        }
      }
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.of(context).pop(value);
  }

  @override
  Widget build(BuildContext context) {
    final med = widget.med;
    final s = med.stock;
    final unit = s.stockUnit.isEmpty ? '' : ' ${s.stockUnit}';
    final textTheme = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final qty = s.stockQty == null ? '未知' : '${_fmtQty(s.stockQty!)}$unit';
    final daily = s.dailyUsage == null ? '—' : '${_fmtQty(s.dailyUsage!)}$unit';
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '补药 · ${med.medName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  IconButton(onPressed: () => Navigator.of(context).pop(), icon: const Icon(Icons.close), tooltip: '关闭'),
                ],
              ),
              const SizedBox(height: 2),
              Text('当前余量：$qty · 每日约用：$daily（每次 ${_fmtQty(s.dosePerTake)}$unit）', style: textTheme.bodySmall?.copyWith(color: scheme.outline)),
              const SizedBox(height: 10),
              TextField(
                controller: _qtyCtrl,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                onSubmitted: (_) => _submit(),
                decoration: InputDecoration(
                  labelText: '本次补充数量 *',
                  hintText: '如 10',
                  helperText: '补充后累加到当前余量；空余量按 0 起算',
                  errorText: _error,
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: <Widget>[
                  Expanded(child: OutlinedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消'))),
                  const SizedBox(width: 10),
                  Expanded(child: FilledButton(onPressed: _submit, child: const Text('确认补药'))),
                ],
              ),
              const SizedBox(height: 4),
            ],
          ),
        ),
      ),
    );
  }
}
