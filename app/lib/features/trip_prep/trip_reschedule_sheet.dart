// ignore_for_file: deprecated_member_use
// E2 行前准备：改期预览并应用（只移动未完成事项的到期日）。
import 'package:flutter/material.dart';

import '../change_impact/change_impact_sections.dart';
import 'trip_prep_api.dart';
import 'trip_reschedule_impact.dart';
import 'trip_prep_widgets.dart';

Future<Map<String, dynamic>?> showTripRescheduleSheet(
  BuildContext context, {
  required TripPrepApi api,
  required String tripId,
  required String initialDeparture,
  required String initialReturn,
}) {
  return showModalBottomSheet<Map<String, dynamic>>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext sheetContext) => _TripRescheduleSheet(
      api: api,
      tripId: tripId,
      initialDeparture: initialDeparture,
      initialReturn: initialReturn,
    ),
  );
}

class _TripRescheduleSheet extends StatefulWidget {
  const _TripRescheduleSheet({
    required this.api,
    required this.tripId,
    required this.initialDeparture,
    required this.initialReturn,
  });

  final TripPrepApi api;
  final String tripId;
  final String initialDeparture;
  final String initialReturn;

  @override
  State<_TripRescheduleSheet> createState() => _TripRescheduleSheetState();
}

class _TripRescheduleSheetState extends State<_TripRescheduleSheet> {
  late final TextEditingController _departure;
  late final TextEditingController _returnDate;
  final GlobalKey _previewKey = GlobalKey();

  Map<String, dynamic>? _preview;
  String? _formError;
  bool _previewBusy = false;
  bool _applyBusy = false;

  bool get _busy => _previewBusy || _applyBusy;

  @override
  void initState() {
    super.initState();
    _departure = TextEditingController(text: widget.initialDeparture);
    _returnDate = TextEditingController();
  }

  @override
  void dispose() {
    _departure.dispose();
    _returnDate.dispose();
    super.dispose();
  }

  bool _isValidDate(String value) =>
      RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value) &&
      DateTime.tryParse(value) != null;

  String? _validate() {
    final dep = _departure.text.trim();
    if (!_isValidDate(dep)) return '请选择新的出发日期。';
    final ret = _returnDate.text.trim();
    if (ret.isNotEmpty) {
      if (!_isValidDate(ret)) return '新返程日期格式不正确，请重新选择。';
      if (ret.compareTo(dep) < 0) return '新返程日期不能早于新出发日期。';
    }
    return null;
  }

  Future<void> _pickDate({required bool isReturn}) async {
    if (_busy) return;
    final controller = isReturn ? _returnDate : _departure;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    var first = DateTime(today.year - 2, today.month, today.day);
    var last = DateTime(today.year + 3, 12, 31);
    final depParsed = DateTime.tryParse(_departure.text.trim());
    if (isReturn && depParsed != null && depParsed.isAfter(first)) {
      first = depParsed;
    }
    if (last.isBefore(first)) last = DateTime(first.year + 3, 12, 31);
    var initial =
        DateTime.tryParse(controller.text.trim()) ?? depParsed ?? today;
    if (initial.isBefore(first)) initial = first;
    if (initial.isAfter(last)) initial = last;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
      helpText: isReturn ? '选择新返程日期' : '选择新出发日期',
      cancelText: '取消',
      confirmText: '确定',
    );
    if (!mounted || picked == null) return;
    setState(() {
      controller.text = isoDate(picked);
      _preview = null;
      _formError = null;
    });
  }

  Future<void> _runPreview() async {
    if (_busy || _previewBusy || _applyBusy) return;
    final error = _validate();
    if (error != null) {
      setState(() {
        _formError = error;
        _preview = null;
      });
      return;
    }
    setState(() {
      _previewBusy = true;
      _formError = null;
    });
    try {
      final ret = _returnDate.text.trim();
      final res = await widget.api.reschedulePreview(
        widget.tripId,
        departureDate: _departure.text.trim(),
        returnDate: ret.isEmpty ? null : ret,
      );
      if (!mounted) return;
      setState(() => _preview = res);
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealPreview());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _formError = describeTripPrepError(e);
        _preview = null;
      });
    } finally {
      if (mounted) setState(() => _previewBusy = false);
    }
  }

  Future<void> _runApply() async {
    if (_busy || _preview == null) return;
    final error = _validate();
    if (error != null) {
      setState(() {
        _formError = error;
        _preview = null;
      });
      return;
    }
    setState(() {
      _applyBusy = true;
      _formError = null;
    });
    try {
      final ret = _returnDate.text.trim();
      // T13：带上本次预览所依据的行程版本，确认时由服务端复查；预览未带版本时保持旧调用。
      final expectedVersion = asInt(_preview?['version'], 0);
      final res = await widget.api.rescheduleApply(
        widget.tripId,
        departureDate: _departure.text.trim(),
        returnDate: ret.isEmpty ? null : ret,
        expectedVersion: expectedVersion > 0 ? expectedVersion : null,
      );
      if (!mounted) return;
      Navigator.of(context).pop(res);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _applyBusy = false;
        // 任何失败都不沿用旧预览：冲突（409）时行程可能已被别人更新，网络失败时写入结果未知，
        // 都必须重新拉取只读预览、核对最新影响后再确认；失败本身不产生任何写入。
        _preview = null;
        _formError = '${describeTripPrepError(e)} 已清除旧预览，请重新预览后再确认。';
      });
    }
  }

  void _revealPreview() {
    if (!mounted) return;
    final ctx = _previewKey.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      alignment: 0.06,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.event_repeat_rounded,
                    size: 22,
                    color: cs.onPrimaryContainer,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        '改期预览 / 应用',
                        style: ts.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        '先看影响，再决定是否应用',
                        style: ts.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: _busy ? null : () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TripPrepInfoBanner(
              icon: Icons.calendar_month_outlined,
              tone: TripPrepBannerTone.neutral,
              title: '当前日期',
              message:
                  '出发 ${formatTripDateWeek(widget.initialDeparture)} → 返程 ${formatTripDateWeek(widget.initialReturn)}',
            ),
            const SizedBox(height: 14),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _departure,
                    enabled: !_busy,
                    readOnly: true,
                    onTap: () => _pickDate(isReturn: false),
                    decoration: const InputDecoration(
                      labelText: '新出发日期（必填）',
                      prefixIcon: Icon(Icons.flight_takeoff_rounded),
                      suffixIcon: Icon(Icons.event_outlined),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _returnDate,
                    enabled: !_busy,
                    readOnly: true,
                    onTap: () => _pickDate(isReturn: true),
                    decoration: const InputDecoration(
                      labelText: '新返程日期（可选）',
                      prefixIcon: Icon(Icons.flight_land_rounded),
                      suffixIcon: Icon(Icons.event_outlined),
                      helperText: '留空则按出发日变动天数自动顺延',
                    ).copyWith(),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TripPrepInfoBanner(
              icon: Icons.info_outline_rounded,
              tone: TripPrepBannerTone.primary,
              title: '只移动未完成事项的到期日',
              message: '已完成事项的到期日与完成时间保持不动；已丢弃事项不受影响，也不会新增或重复任务。',
            ),
            if (_formError != null) ...<Widget>[
              const SizedBox(height: 10),
              TripPrepInlineError(_formError!),
            ],
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _runPreview,
                    icon: _previewBusy
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.fact_check_outlined),
                    label: Text(_previewBusy ? '正在预览…' : '预览影响'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _busy || _preview == null ? null : _runApply,
                    icon: _applyBusy
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.check_rounded),
                    label: Text(_applyBusy ? '正在应用…' : '应用改期'),
                  ),
                ),
              ],
            ),
            if (_preview == null && !_busy)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  '修改日期后需重新预览，确认影响后才能应用。',
                  style: ts.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ),
            if (_preview != null) ...<Widget>[
              const SizedBox(height: 16),
              KeyedSubtree(
                key: _previewKey,
                child: _ReschedulePreviewCard(
                  preview: _preview!,
                  busy: _busy,
                  onApply: _runApply,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 改期影响：共享三栏（本次要改 / 保留不动 / 需要核对），下方保留原「应用改期」按钮。
class _ReschedulePreviewCard extends StatelessWidget {
  const _ReschedulePreviewCard({
    required this.preview,
    required this.busy,
    required this.onApply,
  });

  final Map<String, dynamic> preview;
  final bool busy;
  final VoidCallback onApply;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final impact = buildTripRescheduleImpactPreview(preview);

    return TripPrepCard(
      padding: const EdgeInsets.all(14),
      color: cs.primaryContainer.withValues(alpha: 0.32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.event_repeat_rounded,
                size: 20,
                color: cs.onPrimaryContainer,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '改期影响预览',
                  style: ts.titleSmall?.copyWith(
                    color: cs.onPrimaryContainer,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '确认前只做了只读预览，不会改动行程或任何提醒；点「先不改签」直接关闭、零写入。',
            style: ts.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            tripRescheduleImpactCounts(impact),
            style: ts.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 10),
          ChangeImpactSections(preview: impact),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              key: const ValueKey('trip-reschedule-apply'),
              onPressed: busy ? null : onApply,
              icon: busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.check_rounded),
              label: Text(busy ? '正在应用…' : '按此计划应用改期'),
            ),
          ),
        ],
      ),
    );
  }
}
