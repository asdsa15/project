// ignore_for_file: deprecated_member_use
// E2 行前准备：改期预览并应用（只移动未完成事项的到期日）。
import 'package:flutter/material.dart';

import 'trip_prep_api.dart';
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
      final res = await widget.api.rescheduleApply(
        widget.tripId,
        departureDate: _departure.text.trim(),
        returnDate: ret.isEmpty ? null : ret,
      );
      if (!mounted) return;
      Navigator.of(context).pop(res);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _applyBusy = false;
        _formError = describeTripPrepError(e);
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

/// 改期影响：日期去向、计数、待办移动明细、已完成保持不动的明细。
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
    final from = asMap(preview['from']);
    final to = asMap(preview['to']);
    final counts = asMap(preview['counts']);
    final pending = asMapList(preview['pending']);
    final completed = asMapList(preview['completed_unchanged']);
    final pendingMoved = asInt(counts['pending_moving']);
    final pendingSame = asInt(counts['pending_unchanged']);
    final completedCount = asInt(counts['completed_untouched']);
    final droppedCount = asInt(counts['dropped_untouched']);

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
          const SizedBox(height: 10),
          _DateArrowRow(
            label: '出发日期',
            from: formatTripDateWeek(from['departure_date']),
            to: formatTripDateWeek(to['departure_date']),
          ),
          const SizedBox(height: 4),
          _DateArrowRow(
            label: '返程日期',
            from: formatTripDateWeek(from['return_date']),
            to: formatTripDateWeek(to['return_date']),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              TripPrepTag(
                '待处理待办 ${asInt(counts['pending_total'])} 项',
                dense: true,
              ),
              if (pendingMoved > 0)
                TripPrepTag(
                  '移动到期日 $pendingMoved 项',
                  dense: true,
                  color: cs.tertiaryContainer,
                  foreground: cs.onTertiaryContainer,
                ),
              if (pendingSame > 0)
                TripPrepTag('待办不变 $pendingSame 项', dense: true),
              if (completedCount > 0)
                TripPrepTag('已完成不动 $completedCount 项', dense: true),
              if (droppedCount > 0)
                TripPrepTag('已丢弃不动 $droppedCount 项', dense: true),
            ],
          ),
          if (pending.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            Text(
              '未完成事项（到期日变化）',
              style: ts.labelMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 4),
            for (final task in pending)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(
                        asBool(task['moves'])
                            ? Icons.trending_flat_rounded
                            : Icons.remove_rounded,
                        size: 18,
                        color: asBool(task['moves'])
                            ? cs.primary
                            : cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            asText(task['title'], '准备事项'),
                            style: ts.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                              height: 1.35,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            asBool(task['moves'])
                                ? '到期 ${formatTripDate(task['from_due_date'])} → ${formatTripDate(task['to_due_date'])}'
                                : '到期 ${formatTripDate(task['to_due_date'])}（不变）',
                            style: ts.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
          ],
          if (completed.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            Text(
              '已完成（到期日与完成时间保持不动）',
              style: ts.labelMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 4),
            for (final task in completed)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(
                        Icons.lock_clock_outlined,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            asText(task['title'], '准备事项'),
                            style: ts.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                              height: 1.35,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            '保持到期 ${formatTripDate(task['due_date'])}，不随改期移动',
                            style: ts.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
          ],
          const SizedBox(height: 10),
          Text(
            '应用后：未完成事项的到期日按新出发日重算；已完成事项保持原到期日与完成状态，不会重复，也不会有任何事项被删除。',
            style: ts.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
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

class _DateArrowRow extends StatelessWidget {
  const _DateArrowRow({
    required this.label,
    required this.from,
    required this.to,
  });

  final String label;
  final String from;
  final String to;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final same = from == to;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SizedBox(
          width: 64,
          child: Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Text(
              label,
              style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                from,
                style: ts.bodyMedium?.copyWith(
                  color: same ? cs.onSurface : cs.onSurfaceVariant,
                  decoration: same ? null : TextDecoration.lineThrough,
                ),
              ),
              if (!same)
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        Icons.arrow_forward_rounded,
                        size: 14,
                        color: cs.primary,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          to,
                          style: ts.bodyMedium?.copyWith(
                            color: cs.primary,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
