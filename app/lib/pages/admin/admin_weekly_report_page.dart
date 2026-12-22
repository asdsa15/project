// v1.6 §13.5 每周维护报告页（管理员）。
//
// - 列表 GET /api/admin/maintenance/weekly；「立即生成」POST .../weekly/run（可选 AI 开关）；
// - 报告卡片明确分区：确定性统计（异常次数/最慢样本/积压/容量/费用/重复反馈）
//   与 AI 建议（原因假设/证据/最小验证/已有功能/下周建议）；
// - 样本不足提示、AI 失败回退提示、暂停/恢复自动生成、人工审阅状态与备注、
//   导出 Markdown（复制/保存）；
// - 明确声明：报告不自动改动排期与业务。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/admin_ops_service.dart';
import '../../services/admin_service.dart' show formatAdminTime;
import '../settings/settings_ui.dart';
import 'admin_elevation_page.dart';

class AdminWeeklyReportPage extends StatefulWidget {
  const AdminWeeklyReportPage({
    super.key,
    this.ops,
    this.exportDirectory,
    this.store,
  });

  final AdminOpsService? ops;
  final String? exportDirectory;

  /// 提权会话存储（缺省使用全局单例）；AI 分析需要用途 weekly 的提权会话。
  final AdminElevationStore? store;

  @override
  State<AdminWeeklyReportPage> createState() => _AdminWeeklyReportPageState();
}

class _AdminWeeklyReportPageState extends State<AdminWeeklyReportPage> {
  late final AdminOpsService _ops;
  late final bool _ownsOps;
  late final AdminElevationStore _store;

  bool _loading = true;
  String? _error;
  List<WeeklyMaintenanceReport> _reports = const <WeeklyMaintenanceReport>[];
  bool _paused = false;
  String _nextRunAt = '';
  String _timezone = 'Asia/Shanghai';
  bool _useAi = false;
  bool _running = false;
  bool _busyPause = false;
  String? _runNotice;
  bool _lastRunInsufficient = false;
  bool _lastRunAiFallback = false;
  bool _needElevation = false;

  @override
  void initState() {
    super.initState();
    _ops = widget.ops ?? AdminOpsService();
    _ownsOps = widget.ops == null;
    _store = widget.store ?? AdminElevationStore.instance;
    _store.addListener(_onStoreChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    _store.removeListener(_onStoreChanged);
    if (_ownsOps) _ops.close();
    super.dispose();
  }

  void _onStoreChanged() {
    if (mounted) setState(() {});
  }

  void _openElevation() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AdminElevationPage(ops: _ops, store: _store),
      ),
    );
  }

  String _messageOf(Object e) {
    if (e is AdminOpsApiException) return e.message;
    final raw = e.toString();
    return raw.startsWith('Exception: ') ? raw.substring(11) : raw;
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await _ops.listWeeklyReports();
      if (!mounted) return;
      setState(() {
        _reports = res.reports;
        _paused = res.paused;
        _nextRunAt = res.nextRunAt;
        _timezone = res.timezone;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _messageOf(e);
      });
    }
  }

  Future<void> _run() async {
    if (_running) return;
    String? elevationId;
    if (_useAi) {
      // useAi=true 时服务端要求用途 weekly、target=weekly 的有效提权会话（X-Elevation-Id）。
      final session = _store.session;
      if (session == null ||
          session.purpose != 'weekly' ||
          !ElevationScopes.allows(session.targetScope, 'weekly')) {
        setState(() {
          _running = false;
          _needElevation = true;
          _lastRunInsufficient = false;
          _lastRunAiFallback = false;
          _runNotice = session == null
              ? 'AI 分析需要先开启用途为「每周维护报告」（weekly）的临时提权；仅生成确定性统计则无需提权。'
              : session.purpose != 'weekly'
                  ? '当前提权用途为「${ElevationPurposes.labelOf(session.purpose)}」，AI 分析需要用途「每周维护报告」（weekly）。'
                  : '当前提权范围（${session.targetScope}）不包含 weekly，请重新开启范围包含 weekly 的提权。';
        });
        return;
      }
      elevationId = session.id;
    }
    setState(() {
      _running = true;
      _error = null;
      _runNotice = null;
      _needElevation = false;
      _lastRunInsufficient = false;
      _lastRunAiFallback = false;
    });
    try {
      final report = await _ops.generateWeeklyReport(useAi: _useAi, elevationId: elevationId);
      if (!mounted) return;
      setState(() {
        _running = false;
        if (report != null) {
          _reports = <WeeklyMaintenanceReport>[
            report,
            ..._reports.where((r) => r.id.isEmpty || r.id != report.id),
          ];
          _lastRunInsufficient = !report.sufficient;
          _lastRunAiFallback = report.aiError.isNotEmpty || ((report.useAi || _useAi) && !report.hasAi);
          _runNotice = report.sufficient
              ? (_lastRunAiFallback
                  ? '已生成确定性统计；AI 建议不可用或失败，已回退。'
                  : '已生成每周维护报告。')
              : '样本不足：本周统计样本不足，仅显示确定性统计，请谨慎解读。';
        } else {
          _runNotice = '已触发生成，但服务端未返回报告内容，请刷新列表。';
        }
      });
      _snack('每周维护报告已更新');
      if (report == null) unawaited(_load());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _running = false;
        _error = _messageOf(e);
      });
    }
  }

  Future<void> _togglePaused(bool paused) async {
    if (_busyPause) return;
    setState(() => _busyPause = true);
    try {
      final result = await _ops.setWeeklyPaused(paused);
      if (!mounted) return;
      setState(() {
        _paused = result;
        _busyPause = false;
      });
      _snack(result ? '已暂停每周维护 AI 分析（仅生成确定性统计）' : '已恢复每周维护 AI 分析');
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyPause = false);
      _snack(_messageOf(e));
    }
  }

  Future<void> _markReviewed(WeeklyMaintenanceReport r) async {
    if (r.id.isEmpty) return;
    try {
      final updated = await _ops.updateWeeklyReport(r.id, reviewStatus: 'reviewed');
      if (!mounted) return;
      setState(() {
        _reports = <WeeklyMaintenanceReport>[
          for (final x in _reports)
            if (x.id == r.id) (updated ?? x.copyWith(reviewStatus: 'reviewed')) else x,
        ];
      });
      _snack('已标记为已审阅');
    } catch (e) {
      if (!mounted) return;
      _snack(_messageOf(e));
    }
  }

  Future<void> _editReviewNote(WeeklyMaintenanceReport r) async {
    if (r.id.isEmpty) return;
    final note = await showDialog<String>(
      context: context,
      builder: (_) => _WeeklyNoteDialog(initial: r.reviewNote),
    );
    if (note == null || !mounted) return;
    try {
      final updated = await _ops.updateWeeklyReport(r.id, reviewNote: note);
      if (!mounted) return;
      setState(() {
        _reports = <WeeklyMaintenanceReport>[
          for (final x in _reports)
            if (x.id == r.id) (updated ?? x.copyWith(reviewNote: note)) else x,
        ];
      });
      _snack('已保存审阅备注');
    } catch (e) {
      if (!mounted) return;
      _snack(_messageOf(e));
    }
  }

  String _markdownFor(WeeklyMaintenanceReport r) {
    if (r.markdown.trim().isNotEmpty) return r.markdown.trim();
    return buildWeeklyReportMarkdown(r);
  }

  Future<void> _showExportDialog(WeeklyMaintenanceReport r) async {
    // 服务端 GET .../:id/export?format=md 返回纯文本 Markdown；不可用时回退客户端生成。
    var md = _markdownFor(r);
    if (r.id.isNotEmpty) {
      try {
        final serverMd = await _ops.exportWeeklyReport(r.id);
        if (serverMd.trim().isNotEmpty) md = serverMd.trim();
      } catch (_) {
        // 导出接口不可用（旧版服务端/网络）：保留本地生成 Markdown
      }
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        String? savedPath;
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final cs = Theme.of(ctx).colorScheme;
            return AlertDialog(
              title: const Text('导出每周维护报告（Markdown）'),
              content: SizedBox(
                width: 420,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: SelectableText(
                          md,
                          key: const ValueKey('weekly-markdown-preview'),
                          style: const TextStyle(fontFamily: 'monospace', fontSize: 11, height: 1.45),
                        ),
                      ),
                      if (savedPath != null) ...[
                        const SizedBox(height: 6),
                        SelectableText(
                          '已保存：$savedPath',
                          key: const ValueKey('weekly-markdown-path'),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  key: const ValueKey('weekly-markdown-close'),
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('关闭'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('weekly-markdown-copy'),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: md));
                    if (ctx.mounted) {
                      ScaffoldMessenger.maybeOf(ctx)
                        ?..hideCurrentSnackBar()
                        ..showSnackBar(const SnackBar(content: Text('已复制周报 Markdown')));
                    }
                  },
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  label: const Text('复制'),
                ),
                FilledButton.icon(
                  key: const ValueKey('weekly-markdown-save'),
                  onPressed: () async {
                    try {
                      final stamp = DateTime.now()
                          .toUtc()
                          .toIso8601String()
                          .replaceAll(RegExp(r'[-:TZ.]'), '')
                          .substring(0, 14);
                      final file = await AdminOpsExport.saveTextFile(
                        'lifeos-weekly-$stamp.md',
                        md,
                        directory: widget.exportDirectory,
                      );
                      setDialogState(() => savedPath = file.path);
                    } catch (_) {
                      if (ctx.mounted) {
                        ScaffoldMessenger.maybeOf(ctx)
                          ?..hideCurrentSnackBar()
                          ..showSnackBar(const SnackBar(content: Text('保存失败：无法写入文件')));
                      }
                    }
                  },
                  icon: const Icon(Icons.save_alt_rounded, size: 16),
                  label: const Text('保存'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _kv(BuildContext context, String label, String value, {Key? valueKey}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 78,
            child: Text(label, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
          ),
          Expanded(
            child: Text(value, key: valueKey, style: const TextStyle(fontSize: 12.5, height: 1.45)),
          ),
        ],
      ),
    );
  }

  Widget _bullets(BuildContext context, String title, List<String> items, {Key? key}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(
        key: key,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          if (items.isEmpty)
            Text('—', style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant))
          else
            for (final it in items)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text('· $it', style: const TextStyle(fontSize: 12.5, height: 1.45)),
              ),
        ],
      ),
    );
  }

  Widget _buildReportCard(ColorScheme cs, WeeklyMaintenanceReport r, int index) {
    final rid = r.id.isEmpty ? 'idx$index' : r.id;
    final stats = r.stats;
    final ai = r.ai;
    final aiFallback = r.aiError.isNotEmpty || (r.useAi && (ai == null || ai.isEmpty));
    final period = [r.periodStart, r.periodEnd].where((e) => e.isNotEmpty).join(' ~ ');
    return Container(
      key: ValueKey('weekly-report-$rid'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.event_note_outlined, size: 18, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  period.isEmpty ? '每周维护报告（${r.id.isEmpty ? '最新' : r.id}）' : period,
                  style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  weeklyReviewStatusLabel(r.reviewStatus),
                  key: ValueKey('weekly-review-status-$rid'),
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            [
              if (r.createdAt.isNotEmpty) '生成：${formatAdminTime(r.createdAt)}',
              '模式：${r.useAi ? '确定性统计 + AI 建议' : '确定性统计'}',
              if (r.reviewStatus != 'pending' || r.reviewNote.isNotEmpty)
                '审阅：${weeklyReviewStatusLabel(r.reviewStatus)}${r.reviewNote.isEmpty ? '' : ' · ${r.reviewNote}'}',
            ].join(' · '),
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
          if (!r.sufficient) ...[
            const SizedBox(height: 6),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: cs.errorContainer.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '样本不足：本周统计样本不足，仅显示确定性统计，AI 建议可能不可用。',
                key: ValueKey('weekly-insufficient-notice-$rid'),
                style: TextStyle(fontSize: 12, height: 1.4, color: cs.onErrorContainer),
              ),
            ),
          ],
          const SizedBox(height: 8),
          Text(
            '确定性统计',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.primary),
          ),
          const SizedBox(height: 3),
          Container(
            key: ValueKey('weekly-stats-$rid'),
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
              borderRadius: BorderRadius.circular(10),
            ),
            child: stats == null
                ? Text('服务端未提供统计字段', style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _kv(context, '异常次数', stats.anomalies),
                      _kv(context, '最慢样本', stats.slowestSample),
                      _kv(context, '积压', stats.backlog),
                      _kv(context, '容量', stats.capacity),
                      _kv(context, '费用', stats.cost),
                      _kv(context, '重复反馈', stats.duplicateFeedback),
                    ],
                  ),
          ),
          const SizedBox(height: 8),
          Text(
            'AI 建议（仅基于脱敏统计与主动反馈）',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.secondary),
          ),
          const SizedBox(height: 3),
          Container(
            key: ValueKey('weekly-ai-$rid'),
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: cs.secondaryContainer.withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(10),
            ),
            child: aiFallback || ai == null || ai.isEmpty
                ? Text(
                    aiFallback
                        ? 'AI 建议生成失败或不可用，已回退到仅确定性统计${r.aiError.isEmpty ? '' : '：${r.aiError}'}。'
                        : '本报告未启用 AI 建议（仅确定性统计）。',
                    key: ValueKey('weekly-ai-fallback-$rid'),
                    style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurfaceVariant),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (ai.summary.isNotEmpty) ...[
                        Text(ai.summary, style: const TextStyle(fontSize: 12.5, height: 1.45)),
                        const SizedBox(height: 4),
                      ],
                      _bullets(context, '原因假设', ai.hypotheses, key: ValueKey('weekly-ai-hypotheses-$rid')),
                      _bullets(context, '证据', ai.evidence, key: ValueKey('weekly-ai-evidence-$rid')),
                      _bullets(context, '最小验证', ai.minimalVerification, key: ValueKey('weekly-ai-verify-$rid')),
                      _bullets(context, '已有功能', ai.existingFeatures, key: ValueKey('weekly-ai-existing-$rid')),
                      _bullets(context, '下周建议', ai.nextWeek, key: ValueKey('weekly-ai-next-$rid')),
                    ],
                  ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              OutlinedButton.icon(
                key: ValueKey('weekly-review-$rid'),
                onPressed: r.id.isEmpty ? null : () => _markReviewed(r),
                style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                icon: const Icon(Icons.check_circle_outline_rounded, size: 16),
                label: const Text('标记已审阅'),
              ),
              OutlinedButton.icon(
                key: ValueKey('weekly-review-note-$rid'),
                onPressed: r.id.isEmpty ? null : () => _editReviewNote(r),
                style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                icon: const Icon(Icons.edit_note_rounded, size: 16),
                label: const Text('审阅备注'),
              ),
              OutlinedButton.icon(
                key: ValueKey('weekly-export-$rid'),
                onPressed: () => _showExportDialog(r),
                style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                icon: const Icon(Icons.save_alt_rounded, size: 16),
                label: const Text('导出 Markdown'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SettingsScaffold(
      title: '每周维护报告',
      bodyKey: const ValueKey('admin_weekly_page'),
      children: [
        SettingsSectionLabel('自动生成与范围'),
        SettingsCard(
          padding: const EdgeInsets.all(12),
          children: [
            Text(
              '报告不自动改动排期与业务：确定性统计先于 AI 生成，AI 只基于脱敏统计与主动反馈给出假设与建议，需人工审阅后自行决定。',
              key: const ValueKey('weekly-no-auto-change'),
              style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            SwitchListTile.adaptive(
              key: const ValueKey('weekly-paused-switch'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('暂停每周维护 AI 分析', style: TextStyle(fontSize: 13.5)),
              subtitle: Text(
                _paused
                    ? '当前已暂停（仅生成确定性统计；记录保留，可随时恢复）'
                    : '当前允许 AI 分析${_nextRunAt.isEmpty ? '' : ' · 下次 ${formatAdminTime(_nextRunAt)}'}（时区 $_timezone）',
                key: const ValueKey('weekly-paused-label'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              value: _paused,
              onChanged: _busyPause ? null : _togglePaused,
            ),
            Divider(height: 16, color: cs.outlineVariant.withValues(alpha: 0.4)),
            SwitchListTile.adaptive(
              key: const ValueKey('weekly-ai-switch'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('生成时附带 AI 建议（可选）', style: TextStyle(fontSize: 13.5)),
              subtitle: Text(
                'AI 只使用脱敏统计与主动反馈，不读取成员私人明细；失败自动回退到确定性统计',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              value: _useAi,
              onChanged: (v) => setState(() => _useAi = v),
            ),
            const SizedBox(height: 6),
            FilledButton.icon(
              key: const ValueKey('weekly-run'),
              onPressed: _running ? null : _run,
              icon: _running
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.play_arrow_rounded, size: 18),
              label: Text(_running ? '正在生成…' : '立即生成'),
            ),
            if (_runNotice != null) ...[
              const SizedBox(height: 8),
              Text(
                _runNotice!,
                key: const ValueKey('weekly-run-notice'),
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.45,
                  color: _lastRunInsufficient ? cs.error : cs.onSurfaceVariant,
                ),
              ),
            ],
            if (_needElevation) ...[
              const SizedBox(height: 6),
              OutlinedButton.icon(
                key: const ValueKey('weekly-open-elevation'),
                onPressed: _openElevation,
                style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                icon: const Icon(Icons.verified_user_outlined, size: 16),
                label: const Text('去开启「每周维护报告」提权'),
              ),
            ],
            if (_lastRunInsufficient)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '样本不足：仅展示确定性统计，不据此调整排期。',
                  key: const ValueKey('weekly-insufficient-notice'),
                  style: TextStyle(fontSize: 12, color: cs.error),
                ),
              ),
          ],
        ),
        SettingsSectionLabel('最近报告'),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 20),
            child: Center(child: CircularProgressIndicator(key: ValueKey('weekly-loading'))),
          )
        else if (_error != null)
          SettingsCard(
            padding: const EdgeInsets.all(12),
            children: [
              Text(
                '每周维护报告加载失败：$_error',
                key: const ValueKey('weekly-error'),
                style: TextStyle(fontSize: 12.5, color: cs.error),
              ),
              const SizedBox(height: 6),
              OutlinedButton(
                key: const ValueKey('weekly-retry'),
                onPressed: _load,
                child: const Text('重试'),
              ),
            ],
          )
        else if (_reports.isEmpty)
          SettingsCard(
            padding: const EdgeInsets.all(12),
            children: [
              Text(
                '暂无每周维护报告，点「立即生成」创建第一份',
                key: const ValueKey('weekly-empty'),
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ],
          )
        else
          for (var i = 0; i < _reports.length; i++) _buildReportCard(cs, _reports[i], i),
        const SizedBox(height: 6),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 4),
          child: SettingsNote(
            '每周先生成确定性统计，再允许 AI 仅用脱敏统计与主动反馈生成建议；样本不足会明确标注，'
            '报告不会自动改变排期与业务。停用试验时保留记录。',
          ),
        ),
      ],
    );
  }
}


/// 人工审阅备注对话框（自管 controller，避免退出动画期间提前释放）。
class _WeeklyNoteDialog extends StatefulWidget {
  const _WeeklyNoteDialog({required this.initial});

  final String initial;

  @override
  State<_WeeklyNoteDialog> createState() => _WeeklyNoteDialogState();
}

class _WeeklyNoteDialogState extends State<_WeeklyNoteDialog> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initial);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('人工审阅备注'),
      content: TextField(
        key: const ValueKey('weekly-review-note-input'),
        controller: _ctrl,
        maxLines: 3,
        minLines: 2,
        maxLength: 300,
        decoration: const InputDecoration(
          labelText: '审阅备注（仅管理员可见，不自动改动排期）',
          border: OutlineInputBorder(),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('weekly-review-note-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('weekly-review-note-save'),
          onPressed: () => Navigator.of(context).pop(_ctrl.text.trim()),
          child: const Text('保存备注'),
        ),
      ],
    );
  }
}
