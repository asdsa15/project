// v1.6 §13.3 管理员诊断页（只读）：服务端健康/总览附加字段 + AI 只读诊断问答。
//
// - 优先读取 `/api/diagnostics/health` 并合并 `/api/admin/overview` 附加字段：
//   失败资源、慢接口、错误数、支付统计、AI 用量、备份状态、磁盘/库/附件体积、意见计数；
//   旧服务端 404/403 时降级为本机已知信息（不报错阻断）。
// - AI 诊断问答 `POST /api/admin/diagnostics/ask` 需要用途为 diagnostics 的提权会话
//   （X-Elevation-Id）；回答只读，展示答案/证据/不确定性，证据不足时不猜测原因。
import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/admin_ops_service.dart';
import '../../services/admin_service.dart' show formatAdminCount, formatAdminTime;
import '../../services/api_metrics.dart';
import '../../services/app_state.dart';
import '../settings/settings_ui.dart';
import 'admin_elevation_page.dart';

class AdminDiagnosticsPage extends StatefulWidget {
  const AdminDiagnosticsPage({
    super.key,
    this.ops,
    this.store,
    this.state,
  });

  final AdminOpsService? ops;
  final AdminElevationStore? store;
  final AppState? state;

  @override
  State<AdminDiagnosticsPage> createState() => _AdminDiagnosticsPageState();
}

class _AdminDiagnosticsPageState extends State<AdminDiagnosticsPage> {
  late final AdminOpsService _ops;
  late final bool _ownsOps;
  late final AdminElevationStore _store;
  final TextEditingController _qCtrl = TextEditingController();

  bool _loading = true;
  AdminDiagnosticsSnapshot? _snap;
  String? _error;

  bool _asking = false;
  AdminDiagnosticAnswer? _answer;
  String? _askError;
  String? _askHint;

  static const List<String> _sampleQuestions = <String>[
    '哪项同步失败？',
    '哪周模型频繁降级？',
    '最近备份是否成功校验？',
    '磁盘剩余空间够用吗？',
    '支付解析失败率如何？',
  ];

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
    _qCtrl.dispose();
    if (_ownsOps) _ops.close();
    super.dispose();
  }

  void _onStoreChanged() {
    if (mounted) setState(() {});
  }

  String _messageOf(Object e) {
    if (e is AdminOpsApiException) return e.message;
    final raw = e.toString();
    return raw.startsWith('Exception: ') ? raw.substring(11) : raw;
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final snap = await _ops.fetchDiagnostics(elevationId: _store.session?.id);
      if (!mounted) return;
      setState(() {
        _snap = snap;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _messageOf(e);
        _loading = false;
      });
    }
  }

  Future<void> _ask([String? preset]) async {
    if (_asking) return;
    final question = (preset ?? _qCtrl.text).trim();
    if (question.isEmpty) {
      setState(() => _askError = '请先输入要询问的问题');
      return;
    }
    if (preset != null) _qCtrl.text = preset;
    final session = _store.session;
    if (session == null ||
        session.purpose != 'diagnostics' ||
        !ElevationScopes.allows(session.targetScope, 'diagnostics')) {
      setState(() {
        _askHint = session == null
            ? 'AI 诊断需要先开启用途为「诊断」的临时提权（只读，不修改数据）。'
            : session.purpose != 'diagnostics'
                ? '当前提权用途为「${ElevationPurposes.labelOf(session.purpose)}」，AI 诊断需要用途「诊断」。'
                : '当前提权范围（${session.targetScope}）不包含 diagnostics，请重新开启范围包含 diagnostics 的提权。';
        _askError = null;
        _answer = null;
      });
      return;
    }
    setState(() {
      _asking = true;
      _askError = null;
      _askHint = null;
      _answer = null;
    });
    try {
      final ans = await _ops.askDiagnostics(question: question, elevationId: session.id);
      if (!mounted) return;
      setState(() {
        _asking = false;
        _answer = ans;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _asking = false;
        _askError = _messageOf(e);
      });
    }
  }

  String _uptimeText(int? ms) {
    if (ms == null) return '—';
    final totalSec = ms ~/ 1000;
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    if (h > 0) return '$h 小时 $m 分钟';
    return '$m 分钟';
  }

  String _clientSlowSummary() {
    final recent = ApiMetrics.instance.recent(limit: 50);
    if (recent.isEmpty) return '本机暂无请求记录';
    final sorted = List<ApiMetricEntry>.of(recent)..sort((a, b) => b.durationMs.compareTo(a.durationMs));
    return sorted
        .take(3)
        .map((e) => '${e.method} ${e.pathTemplate} ${e.durationMs}ms ${e.outcome}')
        .join('\n');
  }

  Widget _row(BuildContext context, String label, String value, {Key? valueKey}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 92,
            child: Text(label, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
          ),
          Expanded(
            child: Text(value, key: valueKey, style: const TextStyle(fontSize: 12.5, height: 1.45)),
          ),
        ],
      ),
    );
  }

  Widget _buildServerSection(ColorScheme cs, AdminDiagnosticsSnapshot? s) {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 16),
        child: Center(child: CircularProgressIndicator(key: ValueKey('diag-loading'))),
      );
    }
    if (s == null) {
      final st = widget.state;
      return Column(
        key: const ValueKey('diag-fallback'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '服务端诊断接口不可用（旧版服务端或权限不足）：${_error ?? '未知错误'}',
            key: const ValueKey('diag-error'),
            style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          _row(
            context,
            '失败资源（本机）',
            st == null
                ? '未知'
                : (st.failedResources.isEmpty ? '无' : '${st.failedResources.length} 项：${st.failedResources.take(8).join('、')}'),
            valueKey: const ValueKey('diag-failed-resources'),
          ),
          _row(context, '慢接口 Top3（本机）', _clientSlowSummary(), valueKey: const ValueKey('diag-slowest')),
          const SizedBox(height: 4),
          OutlinedButton(
            key: const ValueKey('diag-retry'),
            onPressed: _load,
            style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
            child: const Text('重试服务端诊断'),
          ),
        ],
      );
    }
    final backup = s.backup;
    final last = s.lastBackup ?? backup?.lastBackup;
    final backupText = last != null
        ? '${last.name.isEmpty ? '备份批次' : last.name} · ${formatAdminTime(last.createdAt)} · ${last.isVerified ? '校验通过' : '未校验'}'
        : (backup != null
            ? '暂无成功校验记录（保留 ${backup.effectiveKeep} 份，时区 ${backup.timezone}）'
            : '服务端未返回备份状态');
    final paymentText = (s.paymentTotal == null && s.paymentFailed == null && s.paymentParseFailed == null)
        ? '—'
        : '总 ${s.paymentTotal ?? '—'} · 失败 ${s.paymentFailed ?? '—'} · '
            '解析失败 ${s.paymentParseFailed ?? '—'}'
            '${s.paymentParseFailureRate == null ? '' : '（失败率 ${(s.paymentParseFailureRate! * 100).toStringAsFixed(1)}%）'}';
    final aiText = (s.aiTokens7d == null && s.aiCalls7d == null && s.aiDegradations == null)
        ? '—'
        : '7 天 Token ${s.aiTokens7d == null ? '—' : formatAdminCount(s.aiTokens7d)} · '
            '调用 ${s.aiCalls7d ?? '—'} · 降级 ${s.aiDegradations ?? '—'}';
    final diskText = (s.diskFreeBytes == null && s.diskTotalBytes == null)
        ? '—'
        : '可用 ${formatOpsBytes(s.diskFreeBytes)} / 总计 ${formatOpsBytes(s.diskTotalBytes)}';
    final feedbackText = (s.feedbackTotal == null && s.feedbackPending == null)
        ? '—'
        : '共 ${s.feedbackTotal ?? '—'} 条 · 待处理 ${s.feedbackPending ?? '—'}'
            '${s.feedbackByCategory.isEmpty ? '' : ' · ${s.feedbackByCategory.entries.map((e) => '${FamilyFeedbackCategories.labelOf(e.key)} ${e.value}').join(' / ')}'}';
    final slowText = s.slowRoutes.isEmpty
        ? '—'
        : s.slowRoutes.take(5).map((r) => r.label).join('\n');
    return Column(
      key: const ValueKey('diag-server-section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _row(
          context,
          '服务状态',
          '${s.status.isEmpty ? '未知' : s.status} · 数据库 ${s.db.isEmpty ? '未知' : s.db} · '
              '版本 ${s.version.isEmpty ? '—' : s.version} · 运行 ${_uptimeText(s.uptimeMs)}',
          valueKey: const ValueKey('diag-status'),
        ),
        _row(
          context,
          '成员/代次',
          '成员 ${s.members ?? '—'}${s.instance.isEmpty ? '' : ' · 实例 ${s.instance}'}',
        ),
        _row(context, '数据库体积', formatOpsBytes(s.dbSizeBytes), valueKey: const ValueKey('diag-db-size')),
        _row(context, '附件占用', formatOpsBytes(s.uploadsSizeBytes), valueKey: const ValueKey('diag-uploads-size')),
        _row(context, '磁盘', diskText, valueKey: const ValueKey('diag-disk')),
        _row(
          context,
          '失败资源',
          s.failedResources.isEmpty ? '无' : '${s.failedResources.length} 项：${s.failedResources.take(8).join('、')}',
          valueKey: const ValueKey('diag-failed-resources'),
        ),
        _row(context, '错误数', s.errorCount == null ? '—' : '${s.errorCount}', valueKey: const ValueKey('diag-errors')),
        _row(context, '慢接口', slowText, valueKey: const ValueKey('diag-slowest')),
        _row(context, '支付解析', paymentText, valueKey: const ValueKey('diag-payment')),
        _row(context, 'AI 用量', aiText, valueKey: const ValueKey('diag-ai')),
        _row(context, '备份状态', backupText, valueKey: const ValueKey('diag-backup')),
        _row(context, '意见箱', feedbackText, valueKey: const ValueKey('diag-feedback')),
        if (s.extra['express'] is Map) ...[
          () {
            final ex = Map<String, dynamic>.from(s.extra['express'] as Map);
            final configured = ex['configured'] == true;
            final exhausted = ex['quota_exhausted'] == true;
            final calls = ex['total_calls'] ?? 0;
            final aliCalls = ex['alicloud_calls'] ?? 0;
            final errCalls = ex['error_calls'] ?? 0;
            final lastErr = (ex['last_error'] ?? '').toString().trim();
            final text = !configured
                ? '未配置 APPCODE（当前走网页兜底）'
                : exhausted
                    ? '⚠ 认证失败或试用额度已用完！请及时续费或更换 APPCODE${lastErr.isNotEmpty ? '（$lastErr）' : ''}'
                    : '已启用阿里云 V2 · 累计 $calls 次（官方 $aliCalls / 异常 $errCalls）';
            return _row(context, '快递接口', text, valueKey: const ValueKey('diag-express'));
          }(),
        ],
        if (s.scheduledJobs.isNotEmpty)
          _row(context, '定时任务', s.scheduledJobs.join('；'), valueKey: const ValueKey('diag-jobs')),
        const SizedBox(height: 2),
        Text(
          '来源：${s.source.isEmpty ? '服务端' : s.source}（只读诊断，不含成员私人明细）',
          style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _buildAnswer(ColorScheme cs) {
    final hint = _askHint;
    final err = _askError;
    final ans = _answer;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'AI 诊断问答（只读）',
          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 4),
        Text(
          'AI 诊断只读授权工具：不会修改任何数据；逐次记录访问；证据不足时明确标注，不猜测原因；提权过期后拒绝继续读取。',
          key: const ValueKey('diag-readonly-notice'),
          style: TextStyle(fontSize: 12, height: 1.45, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (var i = 0; i < _sampleQuestions.length; i++)
              ActionChip(
                key: ValueKey('diag-sample-$i'),
                label: Text(_sampleQuestions[i]),
                visualDensity: VisualDensity.compact,
                onPressed: _asking ? null : () => _ask(_sampleQuestions[i]),
              ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('diag-ask-input'),
          controller: _qCtrl,
          maxLength: 200,
          onChanged: (_) => setState(() {
            _askError = null;
            _askHint = null;
          }),
          decoration: const InputDecoration(
            labelText: '询问诊断问题（如：哪项同步失败？）',
            counterText: '',
            isDense: true,
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 6),
        FilledButton.icon(
          key: const ValueKey('diag-ask-submit'),
          onPressed: _asking ? null : () => _ask(),
          icon: _asking
              ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.psychology_alt_outlined, size: 18),
          label: Text(_asking ? '正在查询…' : '询问 AI 诊断'),
        ),
        if (hint != null) ...[
          const SizedBox(height: 8),
          Text(
            hint,
            key: const ValueKey('diag-ask-hint'),
            style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          OutlinedButton.icon(
            key: const ValueKey('diag-open-elevation'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => AdminElevationPage(ops: _ops, store: _store),
              ),
            ),
            icon: const Icon(Icons.verified_user_outlined, size: 16),
            label: const Text('去开启「诊断」提权'),
          ),
        ],
        if (err != null) ...[
          const SizedBox(height: 8),
          Text(
            err,
            key: const ValueKey('diag-answer-error'),
            style: TextStyle(fontSize: 12.5, color: cs.error),
          ),
        ],
        if (ans != null) ...[
          const SizedBox(height: 10),
          Container(
            key: const ValueKey('diag-answer-card'),
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  ans.question.isEmpty ? '诊断回答' : '问：${ans.question}',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 4),
                Text(
                  ans.answer,
                  key: const ValueKey('diag-answer-text'),
                  style: const TextStyle(fontSize: 13, height: 1.5),
                ),
                const SizedBox(height: 6),
                Text(
                  ans.evidence.isEmpty ? '证据：无' : '证据：\n${ans.evidence.map((e) => '· $e').join('\n')}',
                  key: const ValueKey('diag-answer-evidence'),
                  style: TextStyle(fontSize: 12, height: 1.45, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 4),
                Text(
                  ans.insufficientEvidence
                      ? '不确定性：证据不足，AI 未猜测原因；请补充样本或稍后重试。'
                      : (ans.uncertainty.isEmpty ? '不确定性：未标注' : '不确定性：${ans.uncertainty}'),
                  key: const ValueKey('diag-answer-uncertainty'),
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.45,
                    color: ans.insufficientEvidence ? cs.error : cs.onSurfaceVariant,
                  ),
                ),
                if (ans.aiBasis.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    'AI 依据：${ans.aiBasis}',
                    style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                  ),
                ],
                if (ans.aiError.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    'AI 说明：${ans.aiError}',
                    key: const ValueKey('diag-answer-ai-note'),
                    style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                  ),
                ],
                const SizedBox(height: 2),
                Text(
                  ans.readOnly ? '只读：本次问答未修改任何数据。' : '注意：服务端未声明只读。',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SettingsScaffold(
      title: '管理员诊断',
      bodyKey: const ValueKey('admin_diagnostics_page'),
      children: [
        SettingsSectionLabel('服务端诊断（只读）'),
        SettingsCard(
          padding: const EdgeInsets.all(14),
          children: [
            Row(
              children: [
                Icon(Icons.monitor_heart_outlined, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                const Expanded(
                  child: Text('服务端健康与汇总', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                ),
                IconButton(
                  key: const ValueKey('diag-refresh'),
                  tooltip: '刷新',
                  visualDensity: VisualDensity.compact,
                  onPressed: _loading ? null : _load,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                ),
              ],
            ),
            const SizedBox(height: 4),
            _buildServerSection(cs, _snap),
          ],
        ),
        SettingsSectionLabel('AI 诊断问答'),
        SettingsCard(
          padding: const EdgeInsets.all(14),
          children: [_buildAnswer(cs)],
        ),
        const SizedBox(height: 8),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 4),
          child: SettingsNote(
            '普通诊断不显示成员私密明细；临时查看须明确选择范围并符合授权。'
            'AI 只提供建议，不获得执行权；提权过期后拒绝继续读取。',
          ),
        ),
      ],
    );
  }
}
