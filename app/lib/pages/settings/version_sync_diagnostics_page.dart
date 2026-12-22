// v1.8 profile-slim：「版本与同步诊断」二级页（v2.3 §13.2 重构）。
//
// 承载：
//  - 同步状态摘要（标题优先提示失败资源）与「立即同步 / 仅重试失败项 / 重算目标提醒」；
//  - 数据体检（复用健康中心评估：连接、同步、队列、备份、本地数据、权限、版本、异常）；
//  - 分资源同步诊断（最后尝试/成功、状态、脱敏错误码、传输方式、待发数、最老等待）；
//  - 最近同步指标、最近操作（逻辑操作号 + 请求号）、异常记录（去重/脱敏/一键反馈）；
//  - 地址测速、最近请求指标、同步开关、账号数据分区（封存恢复）、版本与检查更新。
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/account_scope.dart';
import '../../services/api_metrics.dart';
import '../../services/app_state.dart';
import '../../services/backup_models.dart';
import '../../services/diagnostics_models.dart';
import '../../services/error_log_store.dart';
import '../../services/health_center.dart';
import '../../services/local_backup_service.dart';
import '../../services/operation_trace.dart';
import '../../services/sync_toggles.dart';
import '../../theme/tokens.dart';
import '../../utils/app_version.dart';
import 'feedback_page.dart';
import 'health_center_page.dart';
import 'settings_ui.dart';

class VersionSyncDiagnosticsPage extends StatefulWidget {
  final AppState state;
  const VersionSyncDiagnosticsPage({super.key, required this.state});

  @override
  State<VersionSyncDiagnosticsPage> createState() =>
      _VersionSyncDiagnosticsPageState();
}

class _VersionSyncDiagnosticsPageState
    extends State<VersionSyncDiagnosticsPage> {
  AppState get s => widget.state;

  static const String _pageLabel = '版本与同步诊断';

  bool _probeRunning = false;
  String? _probeText;
  List<Map<String, dynamic>> _sealed = <Map<String, dynamic>>[];
  bool _sealedLoading = true;
  List<LocalBackupFileInfo> _backups = const <LocalBackupFileInfo>[];

  @override
  void initState() {
    super.initState();
    ErrorLogStore.instance.currentPageLabel = _pageLabel;
    ErrorLogStore.instance.addListener(_onExternalChange);
    OperationTraceStore.instance.addListener(_onExternalChange);
    _loadSealed();
    _loadBackups();
    _loadErrorLog();
  }

  @override
  void dispose() {
    ErrorLogStore.instance.removeListener(_onExternalChange);
    OperationTraceStore.instance.removeListener(_onExternalChange);
    if (ErrorLogStore.instance.currentPageLabel == _pageLabel) {
      ErrorLogStore.instance.currentPageLabel = '';
    }
    super.dispose();
  }

  void _onExternalChange() {
    if (mounted) setState(() {});
  }

  Future<void> _loadErrorLog() async {
    try {
      await ErrorLogStore.instance.load();
    } catch (_) {}
  }

  Future<void> _loadBackups() async {
    try {
      final list = await LocalBackupService.listBackups();
      if (!mounted) return;
      setState(() => _backups = list);
    } catch (_) {
      if (!mounted) return;
      setState(() => _backups = const <LocalBackupFileInfo>[]);
    }
  }

  Future<void> _loadSealed() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final index = AccountScope.sealedIndex(prefs);
      if (!mounted) return;
      setState(() {
        _sealed = index;
        _sealedLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _sealed = <Map<String, dynamic>>[];
        _sealedLoading = false;
      });
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _open(Widget page) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  Future<void> _retryFailedResources() async {
    if (!s.isConfigured) return;
    if (s.failedResources.isEmpty) {
      _toast('没有失败资源需要重试');
      return;
    }
    _toast('仅重试失败项：${s.failedResources.take(4).join('、')}');
    await s.retryFailedResources();
  }

  void _openFeedback({
    String? category,
    String? action,
    String? prefill,
    bool includeErrors = false,
  }) {
    _open(
      FeedbackPage(
        state: s,
        initialCategory: category,
        pageLabel: _pageLabel,
        actionLabel: action,
        prefillText: prefill,
        includeErrorContext: includeErrors,
      ),
    );
  }

  void _feedbackForError(ErrorLogEntry entry) {
    final time = entry.lastAt.toLocal().toIso8601String();
    final prefill = StringBuffer()
      ..writeln('异常类型：${entry.errorType}')
      ..writeln('发生时间：$time（共 ${entry.count} 次）')
      ..writeln('来源：${entry.source}${(entry.page ?? '').isEmpty ? '' : ' · 页面：${entry.page}'}')
      ..writeln('构建：$kAppBuildTag');
    if (entry.stackSummary.isNotEmpty) {
      prefill
        ..writeln()
        ..writeln('堆栈摘要：')
        ..writeln(entry.stackSummary);
    }
    _openFeedback(
      category: entry.source == 'unknown_exit' ? '异常退出' : '故障',
      action: entry.errorType,
      prefill: prefill.toString(),
      includeErrors: true,
    );
  }

  /// 地址测速（只读、6 秒、不带密钥、不保存）：显示版本/耗时或失败类型与原因。
  Future<void> _probeAddress() async {
    if (_probeRunning) return;
    setState(() {
      _probeRunning = true;
      _probeText = '正在测速（最多 6 秒）…';
    });
    final res = await s.probeServer(s.serverUrl);
    if (!mounted) return;
    final build = (res.buildDate ?? '').trim();
    setState(() {
      _probeRunning = false;
      _probeText = res.ok
          ? '地址可用：服务 v${res.version ?? '未知'}${build.isEmpty ? '' : '（$build）'}，'
                '耗时 ${res.elapsedMs} ms（未带密钥、未保存）'
          : '连接失败（${res.failureKind ?? 'unknown'}）：${res.message}（耗时 ${res.elapsedMs} ms）';
    });
  }

  /// 恢复最近一次封存的旧数据（需二次确认）。
  Future<void> _restoreLatestSealed() async {
    final prefs = await SharedPreferences.getInstance();
    final index = AccountScope.sealedIndex(prefs);
    if (index.isEmpty) {
      await _loadSealed();
      return;
    }
    final latest = index.last;
    final original = (latest['original'] ?? '').toString();
    if (original.isEmpty) return;
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复封存的旧数据？'),
        content: Text(
          '将把封存的旧数据「$original」恢复为原 key（仅当该原 key 当前不存在时生效）。恢复后旧数据可能与现有账号分区数据并存，请确认后再操作。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认恢复'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final restored = await AccountScope.restoreSealedKey(prefs, original);
      await _loadSealed();
      if (!mounted) return;
      _toast(
        restored ? '已恢复「$original」，重新启动或同步后生效' : '未恢复：原 key 已存在或封存值不存在',
      );
    } catch (e) {
      _toast('恢复失败：$e');
    }
  }

  /// 检查更新：拉服务端 /api/app/version，与本地 [kAppVersion] 真实比较后给出结论。
  Future<void> _checkUpdate() async {
    try {
      final v = await s.client.getAppVersion();
      if (!mounted) return;
      final remote = (v['version'] ?? '').toString();
      final status = evaluateUpdate(local: kAppVersion, remote: remote);
      final cs = Theme.of(context).colorScheme;
      final IconData icon;
      final Color color;
      switch (status) {
        case AppUpdateStatus.updateAvailable:
          icon = Icons.system_update_alt;
          color = cs.primary;
          break;
        case AppUpdateStatus.upToDate:
          icon = Icons.verified_outlined;
          color = const Color(0xFF10B981);
          break;
        case AppUpdateStatus.aheadOfServer:
          icon = Icons.science_outlined;
          color = cs.tertiary;
          break;
        case AppUpdateStatus.unknown:
          icon = Icons.help_outline;
          color = cs.error;
          break;
      }
      final buildDate = (v['build_date'] ?? '').toString();
      final changelog = (v['changelog'] ?? '').toString().trim();
      final downloadHint = (v['download_hint'] ?? '').toString().trim();
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('检查更新'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(icon, color: color, size: 22),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        updateSummary(local: kAppVersion, remote: remote),
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '当前安装：v${normalizeVersion(kAppVersion)}（App 内置版本）\n服务端版本：${remote.trim().isEmpty ? '未提供' : 'v${normalizeVersion(remote)}'}'
                  '${buildDate.isEmpty ? '' : '\n更新日期：$buildDate'}',
                  style: const TextStyle(fontSize: 12.5, height: 1.5),
                ),
                if (changelog.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  const Text('更新内容', style: TextStyle(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  Text(changelog, style: const TextStyle(fontSize: 13, height: 1.5)),
                ],
                if (downloadHint.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    downloadHint,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.5,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('知道了'),
            ),
          ],
        ),
      );
    } catch (e) {
      _toast('检查更新失败：$e');
    }
  }

  Future<void> _recalcRules() async {
    try {
      final r = await s.runRulesAndSync();
      if (!mounted) return;
      _toast(
        '规则重算完成：订阅提醒+${r['subTodosCreated']} 证件提醒+${r['certTodosCreated']} 目标更新${r['goalsUpdated']}',
      );
    } catch (e) {
      _toast('重算失败：$e');
    }
  }

  int _diagSortRank(String status) {
    switch (status) {
      case SyncDiagStatus.failed:
        return 0;
      case SyncDiagStatus.deferred:
        return 1;
      case SyncDiagStatus.running:
        return 2;
      case SyncDiagStatus.skipped:
        return 3;
      default:
        return 4;
    }
  }

  Color _statusColor(ColorScheme cs, String status) {
    switch (status) {
      case SyncDiagStatus.ok:
        return kSuccess;
      case SyncDiagStatus.failed:
        return cs.error;
      case SyncDiagStatus.deferred:
      case SyncDiagStatus.running:
        return kWarning;
      default:
        return cs.onSurfaceVariant;
    }
  }

  Widget _buildResourceDiagnostics(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final diags = s.resourceDiagnostics.values.toList(growable: false);
    diags.sort((a, b) {
      final r = _diagSortRank(a.status).compareTo(_diagSortRank(b.status));
      return r != 0 ? r : a.resource.compareTo(b.resource);
    });
    if (diags.isEmpty) {
      return const SettingsNote(
        '暂无分资源记录（同步后自动出现；单拉、批量、降级与跳过分别记录，失败/跳过不会刷新成功时间）。',
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < diags.length; i++) ...[
          if (i > 0) const SizedBox(height: 10),
          _ResourceDiagRow(
            diag: diags[i],
            displayName: s.resourceDisplayName(diags[i].resource),
            statusColor: _statusColor(cs, diags[i].status),
          ),
        ],
      ],
    );
  }

  Widget _buildHealthChecks(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final report = evaluateHealth(
      healthInputFromState(
        s,
        backups: _backups,
        recentErrorCount: ErrorLogStore.instance.entries.length,
      ),
    );
    return Column(
      key: const ValueKey('diagnostics_v23_health_checks'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < report.items.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          InkWell(
            key: ValueKey('diagnostics_v23_health_${report.items[i].id}'),
            onTap: () => _open(HealthCenterPage(state: s)),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    report.items[i].severity == HealthSeverity.ok
                        ? Icons.check_circle_outline_rounded
                        : report.items[i].severity == HealthSeverity.error
                        ? Icons.error_outline_rounded
                        : report.items[i].severity == HealthSeverity.warn
                        ? Icons.warning_amber_rounded
                        : Icons.help_outline_rounded,
                    size: 17,
                    color: report.items[i].severity == HealthSeverity.ok
                        ? kSuccess
                        : report.items[i].severity == HealthSeverity.error
                        ? cs.error
                        : report.items[i].severity == HealthSeverity.warn
                        ? kWarning
                        : cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${report.items[i].title}（${report.items[i].severity.label}）：${report.items[i].detail}',
                      style: const TextStyle(fontSize: 12.5, height: 1.45),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildOperationTrace(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: OperationTraceStore.instance,
      builder: (context, _) {
        final ops = OperationTraceStore.instance.recent();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '最近 ${ops.length} / ${OperationTraceStore.capacity} 个逻辑操作（最新在前）',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton(
                  key: const ValueKey('diagnostics_v23_ops_clear'),
                  onPressed: ops.isEmpty
                      ? null
                      : () => OperationTraceStore.instance.clear(),
                  child: const Text('清空'),
                ),
              ],
            ),
            if (ops.isEmpty)
              Text(
                '暂无操作追踪（手动同步 / 仅重试失败项 / 补发队列 / 发消息后出现；仅内存，不含载荷）',
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
              )
            else
              SingleChildScrollView(
                key: const ValueKey('diagnostics_v23_ops'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final e in ops)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: SelectableText(
                          e.toSummary(),
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            height: 1.35,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildErrorLog(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: ErrorLogStore.instance,
      builder: (context, _) {
        final entries = ErrorLogStore.instance.entries;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '本机异常记录 ${entries.length} 类（去重后最多 ${ErrorLogStore.capacity} 类）',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton(
                  key: const ValueKey('diagnostics_v23_errors_clear'),
                  onPressed: entries.isEmpty
                      ? null
                      : () => ErrorLogStore.instance.clear(),
                  child: const Text('清空'),
                ),
              ],
            ),
            if (entries.isEmpty)
              Text(
                '暂无异常记录（未捕获到未处理异常，也未见未知退出）',
                key: const ValueKey('diagnostics_v23_errors_empty'),
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
              )
            else
              Column(
                key: const ValueKey('diagnostics_v23_errors'),
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < entries.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SelectableText(
                            '${entries[i].errorType} ×${entries[i].count} · '
                            '${entries[i].source}'
                            '${(entries[i].page ?? '').trim().isEmpty ? '' : ' · ${entries[i].page}'}'
                            ' · ${formatRelativeTime(entries[i].lastAt)}',
                            key: ValueKey('diagnostics_v23_error_$i'),
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                              height: 1.35,
                            ),
                          ),
                          if (entries[i].stackSummary.isNotEmpty)
                            Text(
                              entries[i].stackSummary.split('\n').take(3).join('\n'),
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10.5,
                                height: 1.35,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton(
                              key: ValueKey('diagnostics_v23_error_feedback_$i'),
                              onPressed: () => _feedbackForError(entries[i]),
                              child: const Text('反馈此问题'),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final failed = s.failedResources;
        final String headline;
        final Color statusColor;
        final IconData statusIcon;
        if (s.isSyncing) {
          headline = '正在同步…';
          statusColor = cs.primary;
          statusIcon = Icons.sync;
        } else if (failed.isNotEmpty) {
          // §13.2：标题优先提示失败资源（即使当前未连接也保留失败明细）。
          final names = failed.take(4).join('、');
          headline =
              '有 ${failed.length} 项资源同步失败：$names${failed.length > 4 ? ' 等' : ''}';
          statusColor = cs.error;
          statusIcon = Icons.report_problem_outlined;
        } else if (!s.isConfigured) {
          headline = '尚未连接服务器';
          statusColor = cs.onSurfaceVariant;
          statusIcon = Icons.cloud_off_outlined;
        } else if (s.failedOutboxCount > 0) {
          headline = '有 ${s.failedOutboxCount} 项同步失败待重试';
          statusColor = kWarning;
          statusIcon = Icons.error_outline;
        } else if (s.pendingOutboxCount > 0) {
          headline = '有 ${s.pendingOutboxCount} 项待上传';
          statusColor = kWarning;
          statusIcon = Icons.cloud_upload_outlined;
        } else if (s.lastSyncTime == null) {
          headline = '已连接，等待首次同步';
          statusColor = cs.primary;
          statusIcon = Icons.cloud_queue_outlined;
        } else {
          headline = '同步正常';
          statusColor = kSuccess;
          statusIcon = Icons.cloud_done_outlined;
        }
        final lastSync = s.lastSyncTime;
        final oldestWait = [
          s.oldestOutboxWaitMs,
          s.oldestChatWaitMs,
        ].whereType<int>().fold<int?>(null, (a, b) => a == null ? b : (a >= b ? a : b));
        final String hostLabel;
        final uri = Uri.tryParse(s.serverUrl.trim());
        if (uri != null && uri.host.isNotEmpty) {
          hostLabel = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
        } else {
          hostLabel = s.isConfigured ? s.serverUrl.trim() : '未配置';
        }

        return SettingsScaffold(
          title: '版本与同步诊断',
          children: [
            const SettingsSectionLabel('同步诊断'),
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [
                Row(
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: statusColor.withValues(alpha: 0.12),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(statusIcon, size: 20, color: statusColor),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        headline,
                        key: const ValueKey('profile_v18_sync_headline'),
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          height: 1.3,
                        ),
                      ),
                    ),
                  ],
                ),
                if (failed.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    key: const ValueKey('diagnostics_v23_failed_banner'),
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: cs.error.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '失败资源：${failed.map((r) => s.resourceDisplayName(r)).join('、')}'
                      '（其他资源与本地写入不受影响，可仅重试失败项）',
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.45,
                        color: cs.error,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                _DiagnosticRow(label: '最近同步', value: lastSync ?? '尚未同步'),
                _DiagnosticRow(label: '待上传', value: '${s.pendingOutboxCount} 项'),
                _DiagnosticRow(label: '待重试', value: '${s.failedOutboxCount} 项'),
                _DiagnosticRow(
                  label: '聊天待发',
                  value:
                      '${s.chatPendingCount} 项待发 · ${s.chatFailedCount} 项失败',
                ),
                _DiagnosticRow(
                  label: '最老等待',
                  value: oldestWait == null ? '无积压' : formatWaitMs(oldestWait),
                ),
                _DiagnosticRow(label: '服务器', value: hostLabel),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('profile_v18_sync_now'),
                      onPressed: s.isConfigured ? () => s.syncAll() : null,
                      icon: const Icon(Icons.sync, size: 18),
                      label: const Text('立即同步'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('diagnostics_v23_retry_failed'),
                      onPressed: s.isConfigured && failed.isNotEmpty
                          ? _retryFailedResources
                          : null,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('仅重试失败项'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('profile_v18_recalc_rules'),
                      onPressed: s.isConfigured ? _recalcRules : null,
                      icon: const Icon(Icons.calculate_outlined, size: 18),
                      label: const Text('重算目标/提醒'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('diagnostics_v23_health'),
                      onPressed: () => _open(HealthCenterPage(state: s)),
                      icon: const Icon(Icons.monitor_heart_outlined, size: 18),
                      label: const Text('系统健康'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('diagnostics_v23_feedback'),
                      onPressed: () => _openFeedback(action: 'diagnostics'),
                      icon: const Icon(Icons.feedback_outlined, size: 18),
                      label: const Text('反馈报障'),
                    ),
                  ],
                ),
              ],
            ),
            const SettingsSectionLabel('数据体检'),
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [_buildHealthChecks(context)],
            ),
            const SettingsSectionLabel('分资源同步诊断'),
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [
                Container(
                  key: const ValueKey('diagnostics_v23_resource_list'),
                  child: _buildResourceDiagnostics(context),
                ),
              ],
            ),
            const SettingsSectionLabel('最近同步指标'),
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [_SyncMetricsBlock(metrics: s.lastSyncMetrics)],
            ),
            const SettingsSectionLabel('最近操作（操作号 · 请求号）'),
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [_buildOperationTrace(context)],
            ),
            const SettingsSectionLabel('异常记录（脱敏摘要）'),
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [_buildErrorLog(context)],
            ),
            const SettingsSectionLabel('地址测速（不保存/不带密钥）'),
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('diagnostics_v21_probe_button'),
                      onPressed: _probeRunning ? null : _probeAddress,
                      icon: const Icon(Icons.network_ping, size: 18),
                      label: Text(
                        _probeRunning ? '正在测速…' : '地址测速（不保存/不带密钥）',
                      ),
                    ),
                  ],
                ),
                if (_probeText != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    _probeText!,
                    key: const ValueKey('diagnostics_v21_probe_result'),
                    style: const TextStyle(fontSize: 12.5, height: 1.5),
                  ),
                ],
                const SizedBox(height: 8),
                const SettingsNote(
                  '仅访问服务地址的只读健康/版本接口（最多 6 秒），不携带 API Key、不保存配置、不修改任何数据。',
                ),
              ],
            ),
            const SettingsSectionLabel('最近请求（脱敏指标）'),
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [
                ListenableBuilder(
                  listenable: ApiMetrics.instance.revision,
                  builder: (context, _) {
                    final entries = ApiMetrics.instance.recent();
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                '最近 ${entries.length} / ${ApiMetrics.instance.capacity} 条（最新在前）',
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            TextButton(
                              key: const ValueKey('diagnostics_v21_metrics_clear'),
                              onPressed: entries.isEmpty
                                  ? null
                                  : () => ApiMetrics.instance.clear(),
                              child: const Text('清空'),
                            ),
                          ],
                        ),
                        if (entries.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            child: Text(
                              '暂无请求记录（同步/刷新后自动出现；仅保存在内存，不含密钥与正文）',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          )
                        else
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 220),
                            child: SingleChildScrollView(
                              key: const ValueKey('diagnostics_v21_metrics_list'),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  for (final e in entries)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 2,
                                      ),
                                      child: SelectableText(
                                        e.toSummary(),
                                        style: const TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: 11,
                                          height: 1.35,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ],
            ),
            const SettingsSectionLabel('同步开关（本机，离线可关）'),
            SettingsCard(
              padding: const EdgeInsets.symmetric(vertical: 4),
              children: [
                ListenableBuilder(
                  listenable: SyncToggles.instance,
                  builder: (context, _) {
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final key in SyncToggleKeys.all)
                          SwitchListTile(
                            key: ValueKey('diagnostics_v21_toggle_$key'),
                            dense: true,
                            title: Text(
                              SyncToggleKeys.labels[key] ?? key,
                              style: const TextStyle(fontSize: 13.5),
                            ),
                            value: SyncToggles.instance.valueOf(key),
                            onChanged: (v) => SyncToggles.instance.set(key, v),
                          ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: OutlinedButton(
                              key: const ValueKey(
                                'diagnostics_v21_toggle_reset',
                              ),
                              onPressed: () async {
                                for (final key in SyncToggleKeys.all) {
                                  await SyncToggles.instance.set(key, true);
                                }
                              },
                              child: const Text('全部恢复默认'),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ],
            ),
            const SettingsSectionLabel('账号数据分区'),
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [
                _DiagnosticRow(
                  label: '当前分区',
                  value: s.accountScopeKey.isEmpty ? '未确认' : s.accountScopeKey,
                ),
                _DiagnosticRow(
                  label: '服务端实例',
                  value: (s.serverInstance ?? '').trim().isEmpty
                      ? '未提供'
                      : s.serverInstance!,
                ),
                _DiagnosticRow(
                  label: '封存旧数据',
                  value: _sealedLoading ? '读取中…' : '${_sealed.length} 项',
                ),
                if (_sealed.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    '最近封存：${_sealed.last['original'] ?? ''}'
                    '${(_sealed.last['reason'] ?? '').toString().isEmpty ? '' : '（原因 ${_sealed.last['reason']}）'}',
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      key: const ValueKey('diagnostics_v21_restore_sealed'),
                      onPressed: _restoreLatestSealed,
                      icon: const Icon(Icons.settings_backup_restore, size: 18),
                      label: const Text('恢复封存数据'),
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                const SettingsNote(
                  '账号缓存、同步游标与发件箱按「已验证入口 + 服务端实例 + 成员」隔离保存；切换账号不会删除旧分区，归属不明的旧数据会封存并可在此恢复。',
                ),
              ],
            ),
            const SettingsSectionLabel('版本'),
            SettingsCard(
              children: [
                ListTile(
                  key: const ValueKey('profile_v18_version_tile'),
                  leading: Icon(Icons.info_outline, color: cs.primary),
                  title: const Text('当前安装版本'),
                  subtitle: Text('v${normalizeVersion(kAppVersion)}（App 内置版本）'),
                ),
                ListTile(
                  key: const ValueKey('profile_v18_check_update'),
                  leading: Icon(Icons.system_update_outlined, color: cs.primary),
                  title: const Text('检查更新'),
                  subtitle: Text(
                    s.isConfigured ? '向服务器查询最新版本与更新说明' : '连接服务器后可检查更新',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: s.isConfigured ? _checkUpdate : null,
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote('同步诊断只读取本机状态与服务器版本信息，不会修改或清空任何数据。'),
            ),
          ],
        );
      },
    );
  }
}

/// v2.3 §13.2：单资源诊断行（状态、最后尝试/成功、传输、错误码、待发与等待）。
class _ResourceDiagRow extends StatelessWidget {
  const _ResourceDiagRow({
    required this.diag,
    required this.displayName,
    required this.statusColor,
  });

  final ResourceSyncDiagnostic diag;
  final String displayName;
  final Color statusColor;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      key: ValueKey('diagnostics_v23_resource_${diag.resource}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '$displayName（${diag.resource}）',
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  height: 1.3,
                ),
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: statusColor.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                SyncDiagStatus.label(diag.status),
                style: TextStyle(
                  fontSize: 11,
                  height: 1.3,
                  fontWeight: FontWeight.w600,
                  color: statusColor,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 3),
        Text(
          '上次尝试 ${formatRelativeTime(diag.lastAttemptAt)} · '
          '上次成功 ${formatRelativeTime(diag.lastSuccessAt)} · '
          '传输 ${SyncDiagTransport.label(diag.transport)}'
          '${diag.errorCode == null ? '' : ' · 错误码 ${diag.errorCode}'}'
          '${diag.pendingCount > 0 ? ' · 待发 ${diag.pendingCount} 条（最老等待 ${formatWaitMs(diag.oldestWaitMs)}）' : ''}',
          style: TextStyle(
            fontSize: 12,
            height: 1.4,
            color: cs.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// v2.2 §3.1：最近一次同步的脱敏指标（耗时/传输方式/资源成功失败/待补拉）。
class _SyncMetricsBlock extends StatelessWidget {
  const _SyncMetricsBlock({required this.metrics});

  final Map<String, dynamic>? metrics;

  static String _transportLabel(Object? raw) {
    switch (raw?.toString()) {
      case 'batch':
        return '批量拉取（batch）';
      case 'legacy_scheduled':
        return '调度器（legacy）';
      case 'legacy_batches':
        return '分批（legacy）';
      case 'none':
      case null:
      case '':
        return '未记录';
      default:
        return raw.toString();
    }
  }

  @override
  Widget build(BuildContext context) {
    final m = metrics;
    if (m == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 4),
        child: SettingsNote('暂无同步指标（连接服务器并完成一次同步后出现；仅保存在内存，不含密钥与正文）。'),
      );
    }
    final duration = m['duration_ms'];
    final failedNames = (m['failed_resources'] is List)
        ? (m['failed_resources'] as List).map((e) => e.toString()).toList()
        : const <String>[];
    final started = (m['started_at'] ?? '').toString();
    return Column(
      key: const ValueKey('diagnostics_v22_sync_metrics'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _DiagnosticRow(
          label: '耗时',
          value: '${duration ?? 0} ms · ${m['rounds'] ?? 1} 轮',
        ),
        _DiagnosticRow(label: '传输', value: _transportLabel(m['transport'])),
        _DiagnosticRow(
          label: '资源',
          value:
              '成功 ${m['resources_ok'] ?? 0} / 失败 ${m['resources_failed'] ?? 0}',
        ),
        _DiagnosticRow(label: '待补拉', value: '${m['deferred_count'] ?? 0} 项'),
        if (failedNames.isNotEmpty)
          _DiagnosticRow(
            label: '失败项',
            value:
                failedNames.take(8).join('、') +
                (failedNames.length > 8 ? ' 等 ${failedNames.length} 项' : ''),
          ),
        if (m['outbox_flushed'] != null)
          _DiagnosticRow(label: '补发写', value: '${m['outbox_flushed']} 条'),
        if (started.isNotEmpty)
          _DiagnosticRow(label: '开始于', value: started),
      ],
    );
  }
}

class _DiagnosticRow extends StatelessWidget {
  const _DiagnosticRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(
              label,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontSize: 13, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }
}
