// ignore_for_file: deprecated_member_use
// E2 行前准备：退票/取消预览——显式选择要保留的未完成事项，已完成事项始终保留。
import 'package:flutter/material.dart';

import 'trip_prep_api.dart';
import 'trip_prep_widgets.dart';

Future<Map<String, dynamic>?> showTripCancelSheet(
  BuildContext context, {
  required TripPrepApi api,
  required String tripId,
}) {
  return showModalBottomSheet<Map<String, dynamic>>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext sheetContext) =>
        _TripCancelSheet(api: api, tripId: tripId),
  );
}

class _TripCancelSheet extends StatefulWidget {
  const _TripCancelSheet({required this.api, required this.tripId});

  final TripPrepApi api;
  final String tripId;

  @override
  State<_TripCancelSheet> createState() => _TripCancelSheetState();
}

class _TripCancelSheetState extends State<_TripCancelSheet> {
  final Set<String> _keepIds = <String>{};
  Map<String, dynamic>? _preview;
  Object? _loadError;
  String? _formError;
  bool _loading = true;
  bool _applying = false;

  @override
  void initState() {
    super.initState();
    _loadPreview();
  }

  Future<void> _loadPreview() async {
    try {
      final res = await widget.api.cancelPreview(widget.tripId);
      if (!mounted) return;
      setState(() {
        _preview = res;
        _loading = false;
        _loadError = null;
        _formError = null;
        _keepIds
          ..clear()
          ..addAll(
            asMapList(res['pending'])
                .map((t) => asText(t['id']))
                .where((id) => id.isNotEmpty),
          );
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e;
      });
    }
  }

  Future<void> _reload() async {
    if (_applying) return;
    setState(() {
      _loading = true;
      _loadError = null;
      _formError = null;
    });
    await _loadPreview();
  }

  Future<void> _apply() async {
    final preview = _preview;
    if (_applying || preview == null) return;
    final pending = asMapList(preview['pending']);
    final completed = asMapList(preview['completed']);
    final dropCount = pending
        .where((t) => !_keepIds.contains(asText(t['id'])))
        .length;

    if (dropCount > 0) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AlertDialog(
          icon: const Icon(Icons.delete_sweep_outlined),
          title: Text('确认丢弃 $dropCount 项未完成事项？'),
          content: Text(
            '丢弃后不能恢复勾选。已完成事项始终保留（当前 ${completed.length} 项），不会被删除或改动；其它未勾选的待办会标记为已丢弃。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text('确认丢弃 $dropCount 项'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
    }

    setState(() {
      _applying = true;
      _formError = null;
    });
    try {
      final pendingIds = pending
          .map((t) => asText(t['id']))
          .where((id) => id.isNotEmpty)
          .toSet();
      final keep = _keepIds.where(pendingIds.contains).toList(growable: false);
      final res = await widget.api.cancelApply(widget.tripId, keep);
      if (!mounted) return;
      Navigator.of(context).pop(res);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _applying = false;
        _formError = describeTripPrepError(e);
      });
    }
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
                    color: cs.tertiaryContainer,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.event_busy_rounded,
                    size: 22,
                    color: cs.onTertiaryContainer,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        '退票 / 取消处理',
                        style: ts.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        '先预览，再明确哪些未完成事项需要保留',
                        style: ts.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: _applying
                      ? null
                      : () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 40),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    CircularProgressIndicator(),
                    SizedBox(height: 12),
                    Text('正在检查可丢弃事项…'),
                  ],
                ),
              )
            else if (_loadError != null)
              TripPrepErrorPanel(
                message: describeTripPrepError(_loadError!),
                onRetry: _reload,
              )
            else if (_preview != null)
              ..._buildContent(context, _preview!),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildContent(
    BuildContext context,
    Map<String, dynamic> preview,
  ) {
    final theme = Theme.of(context);
    final ts = theme.textTheme;
    final cs = theme.colorScheme;
    final pending = asMapList(preview['pending']);
    final completed = asMapList(preview['completed']);
    final alreadyDropped = asMapList(preview['already_dropped']);
    final alreadyCancelled = asBool(preview['already_cancelled']);
    final cancelledAt = preview['cancelled_at'];
    final keptPendingCount = pending
        .where((t) => _keepIds.contains(asText(t['id'])))
        .length;
    final dropCount = pending.length - keptPendingCount;

    return <Widget>[
      if (alreadyCancelled)
        TripPrepInfoBanner(
          icon: Icons.history_rounded,
          tone: TripPrepBannerTone.warning,
          title: '该行程已标记退票/取消（${formatTripDateTime(cancelledAt)}）',
          message: '已完成事项仍然保留；剩余的未完成事项可继续决定保留或丢弃，已丢弃的事项不会恢复。',
        )
      else
        const TripPrepInfoBanner(
          icon: Icons.checklist_rtl_rounded,
          tone: TripPrepBannerTone.primary,
          title: '选择要保留的未完成事项',
          message: '取消勾选的事项会在应用后被丢弃且不能恢复；已完成事项始终保留，即使不在保留列表中。',
        ),
      const SizedBox(height: 6),
      TripPrepSectionTitle(
        '未完成事项',
        subtitle: '勾选 = 保留；取消勾选 = 应用后丢弃',
        trailing: TripPrepTag(
          '保留 $keptPendingCount / ${pending.length}',
          dense: true,
          color: cs.secondaryContainer,
          foreground: cs.onSecondaryContainer,
        ),
      ),
      if (pending.isEmpty)
        const TripPrepCard(
          padding: EdgeInsets.all(14),
          child: Text('没有未完成事项需要处理。'),
        )
      else
        TripPrepCard(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final task in pending) _buildPendingTile(context, task),
            ],
          ),
        ),
      const SizedBox(height: 6),
      TripPrepSectionTitle(
        '已完成（始终保留，不会删除）',
        trailing: TripPrepTag(
          '${completed.length} 项',
          dense: true,
          color: cs.primaryContainer,
          foreground: cs.onPrimaryContainer,
        ),
      ),
      if (completed.isEmpty)
        const TripPrepCard(padding: EdgeInsets.all(14), child: Text('没有已完成事项。'))
      else
        TripPrepCard(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final task in completed)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Icon(
                          Icons.lock_outline_rounded,
                          size: 18,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(width: 9),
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
                              '到期 ${formatTripDate(task['due_date'])}${asText(task['completed_at']).isNotEmpty ? ' · 完成于 ${formatTripDateTime(task['completed_at'])}' : ''}',
                              style: ts.bodySmall?.copyWith(
                                color: cs.onSurfaceVariant,
                                height: 1.4,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      TripPrepTag(
                        '始终保留',
                        dense: true,
                        color: cs.primaryContainer,
                        foreground: cs.onPrimaryContainer,
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      if (alreadyDropped.isNotEmpty) ...<Widget>[
        const SizedBox(height: 6),
        TripPrepSectionTitle(
          '此前已丢弃',
          subtitle: '仅记录，不可恢复',
          trailing: TripPrepTag('${alreadyDropped.length} 项', dense: true),
        ),
        TripPrepCard(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final task in alreadyDropped)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Icon(
                          Icons.remove_circle_outline_rounded,
                          size: 18,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          asText(task['title'], '准备事项'),
                          style: ts.bodyMedium?.copyWith(
                            color: cs.onSurfaceVariant,
                            decoration: TextDecoration.lineThrough,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '已于 ${formatTripDateTime(task['dropped_at'])} 丢弃',
                        style: ts.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
      if (_formError != null) ...<Widget>[
        const SizedBox(height: 12),
        TripPrepInlineError(_formError!),
      ],
      const SizedBox(height: 14),
      Text(
        '保留未完成 $keptPendingCount 项 · 丢弃 $dropCount 项 · 已完成 ${completed.length} 项始终保留（不删除）',
        style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant, height: 1.45),
      ),
      const SizedBox(height: 8),
      SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          onPressed: _applying ? null : _apply,
          icon: _applying
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.check_circle_outline_rounded),
          label: Text(
            _applying
                ? '正在应用…'
                : dropCount > 0
                ? '确认应用（丢弃 $dropCount 项未完成）'
                : '确认应用（保留全部未完成）',
          ),
        ),
      ),
      const SizedBox(height: 6),
      Text(
        '应用只改变清单事项的状态，不删除行程；已完成事项不会被删除或改动。',
        style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant, height: 1.45),
      ),
    ];
  }

  Widget _buildPendingTile(BuildContext context, Map<String, dynamic> task) {
    final ts = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final id = asText(task['id']);
    final keep = _keepIds.contains(id);
    final offset = asInt(task['offset_days']);
    return CheckboxListTile(
      value: keep,
      controlAffinity: ListTileControlAffinity.leading,
      contentPadding: const EdgeInsets.only(left: 6, right: 10),
      dense: true,
      visualDensity: VisualDensity.compact,
      onChanged: _applying || id.isEmpty
          ? null
          : (bool? value) {
              setState(() {
                if (value == true) {
                  _keepIds.add(id);
                } else {
                  _keepIds.remove(id);
                }
                _formError = null;
              });
            },
      title: Text(
        asText(task['title'], '准备事项'),
        style: ts.bodyMedium?.copyWith(
          fontWeight: FontWeight.w600,
          height: 1.35,
          color: keep ? cs.onSurface : cs.error,
        ),
      ),
      subtitle: Text(
        '到期 ${formatTripDate(task['due_date'])} · 出发${offset == 0 ? '当天' : '前 ${offset.abs()} 天'}',
        style: ts.bodySmall?.copyWith(color: cs.onSurfaceVariant, height: 1.4),
      ),
      secondary: TripPrepTag(
        keep ? '保留' : '将丢弃',
        dense: true,
        color: keep ? cs.secondaryContainer : cs.errorContainer,
        foreground: keep ? cs.onSecondaryContainer : cs.onErrorContainer,
      ),
    );
  }
}
