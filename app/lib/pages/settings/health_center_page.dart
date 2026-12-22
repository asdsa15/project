// §13.3 家庭健康中心（客户端）：统一「系统健康与数据体检」。
//
// 成员视角：每项显示严重度、影响、上次成功与动作（立即同步 / 仅重试失败项 /
// 导出与导入备份 / 反馈报障 / 系统权限设置等）；备份状态「未知」与「失败」分开；
// 积压 >30 分钟提醒、>2 小时或有失败升级。
// 管理员视角：额外展示客户端已知汇总（失败资源、队列、异常、慢接口、版本、备份），
// 注明服务端管理员诊断在控制台/后续接口。
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../../services/admin_ops_service.dart';
import '../../services/api_metrics.dart';
import '../../services/app_state.dart';
import '../../services/backup_models.dart';
import '../../services/connection_probe.dart';
import '../../services/error_log_store.dart';
import '../../services/health_center.dart';
import '../../services/local_backup_service.dart';
import '../../services/native_bridge.dart';
import '../../services/operation_trace.dart';
import '../../theme/tokens.dart';
import '../../utils/app_version.dart';
import 'backup_export_page.dart';
import 'connection_and_account_page.dart';
import 'feedback_page.dart';
import 'server_backup_status_card.dart';
import 'settings_ui.dart';
import 'version_sync_diagnostics_page.dart';

class HealthCenterPage extends StatefulWidget {
  final AppState state;

  /// 测试可注入：本机备份列表加载（默认 `LocalBackupService.listBackups`）。
  final Future<List<LocalBackupFileInfo>> Function()? backupLoader;

  /// 测试可注入：通知权限（默认 Android 上走 NativeBridge，其他平台为未知 null）。
  final Future<bool?> Function()? notificationPermissionLoader;

  /// 测试可注入：使用情况权限。
  final Future<bool?> Function()? usagePermissionLoader;

  /// 测试可注入的固定时间。
  final DateTime? now;

  /// 测试可注入：服务端备份状态（`/api/admin/backup`，仅管理员）。
  final Future<ServerBackupStatus> Function()? backupStatusLoader;

  const HealthCenterPage({
    super.key,
    required this.state,
    this.backupLoader,
    this.notificationPermissionLoader,
    this.usagePermissionLoader,
    this.now,
    this.backupStatusLoader,
  });

  @override
  State<HealthCenterPage> createState() => _HealthCenterPageState();
}

class _HealthCenterPageState extends State<HealthCenterPage> {
  AppState get s => widget.state;

  static const String _pageLabel = '系统健康';

  List<LocalBackupFileInfo> _backups = const <LocalBackupFileInfo>[];
  bool? _notificationPermission;
  bool? _usagePermission;
  ConnectionProbeResult? _probe;
  bool _probing = false;
  String? _probeText;

  @override
  void initState() {
    super.initState();
    ErrorLogStore.instance.currentPageLabel = _pageLabel;
    ErrorLogStore.instance.addListener(_onExternalChange);
    OperationTraceStore.instance.addListener(_onExternalChange);
    unawaited(_loadBackups());
    unawaited(_loadPermissions());
    unawaited(ErrorLogStore.instance.load());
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

  Future<void> _loadBackups() async {
    try {
      final loader = widget.backupLoader;
      final list = loader != null
          ? await loader()
          : await LocalBackupService.listBackups();
      if (!mounted) return;
      setState(() => _backups = list);
    } catch (_) {
      if (!mounted) return;
      setState(() => _backups = const <LocalBackupFileInfo>[]);
    }
  }

  Future<void> _loadPermissions() async {
    bool? notif;
    bool? usage;
    try {
      final nl = widget.notificationPermissionLoader;
      final ul = widget.usagePermissionLoader;
      if (nl != null) {
        notif = await nl();
      } else if (Platform.isAndroid) {
        notif = await NativeBridge.hasNotificationPermission();
      }
      if (ul != null) {
        usage = await ul();
      } else if (Platform.isAndroid) {
        usage = await NativeBridge.hasUsagePermission();
      }
    } catch (_) {
      notif = null;
      usage = null;
    }
    if (!mounted) return;
    setState(() {
      _notificationPermission = notif;
      _usagePermission = usage;
    });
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

  Future<void> _probeServer() async {
    if (_probing) return;
    setState(() {
      _probing = true;
      _probeText = '正在探测服务器（最多 6 秒，不带密钥）…';
    });
    final res = await s.probeServer(s.serverUrl);
    if (!mounted) return;
    setState(() {
      _probing = false;
      _probe = res;
      _probeText = res.ok
          ? '服务器可用：v${res.version ?? '未知'}，耗时 ${res.elapsedMs} ms'
          : '探测失败（${res.failureKind ?? 'unknown'}），耗时 ${res.elapsedMs} ms';
    });
  }

  Future<void> _openSystemSettings(Future<void> Function() open) async {
    try {
      await open();
    } catch (_) {
      _toast('无法打开系统设置，请手动到系统设置中授权');
    }
  }

  void _runAction(String actionId) {
    switch (actionId) {
      case HealthActions.syncNow:
        if (!s.isConfigured) {
          _toast('尚未配置服务器，请先完成连接设置');
          return;
        }
        unawaited(s.syncAll());
        _toast('已开始同步');
      case HealthActions.retryFailed:
        if (!s.isConfigured) return;
        if (s.failedResources.isEmpty) {
          _toast('没有失败资源需要重试');
          return;
        }
        unawaited(s.retryFailedResources());
        _toast('仅重试失败项');
      case HealthActions.probeServer:
        if (!s.isConfigured) {
          _toast('尚未配置服务器地址');
          return;
        }
        unawaited(_probeServer());
      case HealthActions.openDiagnostics:
        _open(VersionSyncDiagnosticsPage(state: s));
      case HealthActions.openBackup:
        _open(BackupExportPage(state: s));
      case HealthActions.openFeedback:
        _open(FeedbackPage(state: s, pageLabel: _pageLabel));
      case HealthActions.openConnection:
        _open(ConnectionAndAccountPage(state: s));
      case HealthActions.openNotificationSettings:
        unawaited(
          _openSystemSettings(NativeBridge.openNotificationSettings),
        );
      case HealthActions.openUsageSettings:
        unawaited(_openSystemSettings(NativeBridge.openUsageSettings));
      case HealthActions.feedbackError:
        _open(
          FeedbackPage(
            state: s,
            initialCategory: '异常退出',
            pageLabel: _pageLabel,
            actionLabel: 'error_log',
            includeErrorContext: true,
          ),
        );
      default:
        break;
    }
  }

  Color _severityColor(ColorScheme cs, HealthSeverity sev) {
    switch (sev) {
      case HealthSeverity.ok:
        return kSuccess;
      case HealthSeverity.warn:
        return kWarning;
      case HealthSeverity.error:
        return cs.error;
      case HealthSeverity.unknown:
        return cs.onSurfaceVariant;
    }
  }

  IconData _severityIcon(HealthSeverity sev) {
    switch (sev) {
      case HealthSeverity.ok:
        return Icons.check_circle_outline_rounded;
      case HealthSeverity.warn:
        return Icons.warning_amber_rounded;
      case HealthSeverity.error:
        return Icons.error_outline_rounded;
      case HealthSeverity.unknown:
        return Icons.help_outline_rounded;
    }
  }

  Widget _infoRow(BuildContext context, String label, String value) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 78,
            child: Text(
              label,
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontSize: 12.5, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }

  String _slowestApisSummary() {
    final recent = ApiMetrics.instance.recent(limit: 50);
    if (recent.isEmpty) return '暂无请求记录';
    final sorted = List<ApiMetricEntry>.of(recent)
      ..sort((a, b) => b.durationMs.compareTo(a.durationMs));
    return sorted
        .take(3)
        .map(
          (e) =>
              '${e.method} ${e.pathTemplate} ${e.durationMs}ms ${e.outcome}',
        )
        .join('\n');
  }

  Widget _buildAdminSummary(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final errors = ErrorLogStore.instance.entries;
    final backupText = _backups.isEmpty
        ? '暂无本机备份'
        : '${_backups.first.fileName}（${_backups.first.valid ? '校验通过' : '校验失败'}）';
    final metrics = s.lastSyncMetrics;
    final metricsText = metrics == null
        ? '暂无同步指标'
        : '耗时 ${metrics['duration_ms'] ?? 0}ms · 传输 ${metrics['transport'] ?? '-'} · '
              '失败 ${metrics['resources_failed'] ?? 0} 项';
    return Column(
      key: const ValueKey('health_v23_admin_summary'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.admin_panel_settings_outlined, size: 20, color: cs.primary),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                '管理员汇总（本机已知）',
                style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        _infoRow(
          context,
          '失败资源',
          s.failedResources.isEmpty
              ? '无'
              : '${s.failedResources.length} 项：${s.failedResources.take(8).join('、')}',
        ),
        _infoRow(
          context,
          '队列',
          '写队列 待发 ${s.pendingOutboxCount} / 失败 ${s.failedOutboxCount}；'
              '聊天 待发 ${s.chatPendingCount} / 失败 ${s.chatFailedCount}',
        ),
        _infoRow(
          context,
          '异常记录',
          '${errors.length} 类（累计 ${errors.fold<int>(0, (a, e) => a + e.count)} 次，仅本机脱敏摘要）',
        ),
        _infoRow(context, '慢接口 Top3', _slowestApisSummary()),
        _infoRow(
          context,
          '版本',
          'App v${normalizeVersion(kAppVersion)}（$kAppBuildTag） · 服务端 '
              '${(_probe?.version ?? '').trim().isEmpty ? '未知（未探测）' : 'v${normalizeVersion(_probe!.version!)}'}',
        ),
        _infoRow(context, '本机备份', backupText),
        _infoRow(context, '最近同步', metricsText),
        const SizedBox(height: 6),
        const SettingsNote(
          '服务端管理员诊断（磁盘、定时任务、服务端备份状态、支付解析失败率、AI 模型与工具耗时）'
          '请前往管理员控制台或后续管理员接口查看；本页仅汇总本机已知信息。',
        ),
      ],
    );
  }

  Widget _buildItemCard(BuildContext context, HealthItem item) {
    final cs = Theme.of(context).colorScheme;
    final color = _severityColor(cs, item.severity);
    return SettingsCard(
      key: ValueKey('health_v23_item_${item.id}'),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(_severityIcon(item.severity), size: 20, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                item.title,
                style: const TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  height: 1.3,
                ),
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                item.severity.label,
                key: ValueKey('health_v23_item_${item.id}_severity'),
                style: TextStyle(
                  fontSize: 11,
                  height: 1.3,
                  fontWeight: FontWeight.w600,
                  color: color,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(item.detail, style: const TextStyle(fontSize: 13, height: 1.45)),
        const SizedBox(height: 4),
        Text(
          '影响：${item.impact}',
          style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 2),
        Text(
          item.lastSuccessLabel,
          key: ValueKey('health_v23_item_${item.id}_last_success'),
          style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant),
        ),
        if (item.actions.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final action in item.actions)
                OutlinedButton(
                  key: ValueKey('health_v23_action_${item.id}_$action'),
                  onPressed: () => _runAction(action),
                  child: Text(HealthActions.labelOf(action)),
                ),
            ],
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        final report = evaluateHealth(
          healthInputFromState(
            s,
            backups: _backups,
            notificationPermission: _notificationPermission,
            usagePermission: _usagePermission,
            serverVersion: _probe?.version,
            recentErrorCount: ErrorLogStore.instance.entries.length,
          ),
          now: widget.now,
        );
        final overall = report.overall;
        final overallColor = _severityColor(cs, overall);
        return SettingsScaffold(
          title: '系统健康与数据体检',
          bodyKey: const ValueKey('health_v23_root_list'),
          children: [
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
                        color: overallColor.withValues(alpha: 0.12),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        _severityIcon(overall),
                        size: 20,
                        color: overallColor,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            report.overallLabel,
                            key: const ValueKey('health_v23_overall'),
                            style: const TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                              height: 1.3,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '异常 ${report.countOf(HealthSeverity.error)} · '
                            '留意 ${report.countOf(HealthSeverity.warn)} · '
                            '未知 ${report.countOf(HealthSeverity.unknown)} · '
                            '正常 ${report.countOf(HealthSeverity.ok)}',
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('health_v23_sync_now'),
                      onPressed: s.isConfigured ? () => _runAction(HealthActions.syncNow) : null,
                      icon: const Icon(Icons.sync, size: 18),
                      label: const Text('立即同步'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('health_v23_retry_failed'),
                      onPressed: s.isConfigured && s.failedResources.isNotEmpty
                          ? () => _runAction(HealthActions.retryFailed)
                          : null,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: const Text('仅重试失败项'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('health_v23_export_backup'),
                      onPressed: () => _open(BackupExportPage(state: s)),
                      icon: const Icon(Icons.save_alt_rounded, size: 18),
                      label: const Text('导出本机备份'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('health_v23_import_sync'),
                      onPressed: () => _open(BackupExportPage(state: s)),
                      icon: const Icon(Icons.settings_backup_restore, size: 18),
                      label: const Text('导入与同步'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('health_v23_feedback'),
                      onPressed: () => _runAction(HealthActions.openFeedback),
                      icon: const Icon(Icons.feedback_outlined, size: 18),
                      label: const Text('反馈报障'),
                    ),
                  ],
                ),
                if (_probeText != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    _probeText!,
                    key: const ValueKey('health_v23_probe_result'),
                    style: const TextStyle(fontSize: 12.5, height: 1.5),
                  ),
                ],
              ],
            ),
            const SettingsSectionLabel('数据体检（逐项严重度与动作）'),
            for (final item in report.items) _buildItemCard(context, item),
            if (s.isAdmin) ...[
              const SettingsSectionLabel('管理员'),
              SettingsCard(
                padding: const EdgeInsets.all(16),
                children: [_buildAdminSummary(context)],
              ),
              SettingsCard(
                padding: const EdgeInsets.all(14),
                children: [
                  ServerBackupStatusCard(
                    isAdmin: true,
                    configured: s.isConfigured,
                    loader: widget.backupStatusLoader,
                  ),
                ],
              ),
            ] else ...[
              const SettingsSectionLabel('服务端备份'),
              SettingsCard(
                padding: const EdgeInsets.all(14),
                children: [
                  ServerBackupStatusCard(
                    isAdmin: false,
                    configured: s.isConfigured,
                    loader: widget.backupStatusLoader,
                  ),
                ],
              ),
            ],
            const SettingsSectionLabel('更多'),
            SettingsCard(
              children: [
                SettingsRow(
                  key: const ValueKey('health_v23_open_diagnostics'),
                  icon: Icons.sync_outlined,
                  title: '版本与同步诊断',
                  summary: '分资源同步状态 · 请求指标 · 操作追踪 · 异常记录 · 同步开关',
                  onTap: () => _open(VersionSyncDiagnosticsPage(state: s)),
                ),
                SettingsRow(
                  key: const ValueKey('health_v23_open_feedback'),
                  icon: Icons.feedback_outlined,
                  title: '意见反馈与报障',
                  summary: '离线预览 · 复制 · 导出（默认不上传）',
                  onTap: () => _open(FeedbackPage(state: s, pageLabel: _pageLabel)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote(
                '健康检查只读取本机状态；积压超过 30 分钟提醒，超过 2 小时或有失败升级提示；'
                '备份「未知」表示尚未导出或无法判定，与「失败」（最近备份校验失败）分开。',
              ),
            ),
          ],
        );
      },
    );
  }
}
