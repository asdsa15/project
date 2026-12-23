// v1.8 profile-slim：「数据备份与导出」二级页。
//
// 承载原 ProfilePage 的「数据导出与备份」卡片：导出 JSON、导出账单 CSV、管理员立即云端快照。
// 交互、文案与服务端接口保持原样（s.client.exportData / triggerAdminBackup）。
//
// v2.2 P0：新增「本机完整备份（换机/迁移前）」——导出设置/草稿/队列/未同步附件/版本清单
// 到本机文件（SHA-256 校验），列出已有本机备份，校验后预览并确认导入（导入后对账补发）。
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'version_sync_diagnostics_page.dart';
import 'package:flutter/services.dart';

import '../../services/admin_ops_service.dart';
import '../../services/app_state.dart';
import '../../services/backup_models.dart';
import '../../services/local_backup_service.dart';
import '../../utils/app_version.dart';
import 'server_backup_status_card.dart';
import 'settings_ui.dart';

class BackupExportPage extends StatefulWidget {
  final AppState state;

  /// 测试可注入：服务端备份状态（`/api/admin/backup`，仅管理员）。
  final Future<ServerBackupStatus> Function()? backupStatusLoader;

  const BackupExportPage({super.key, required this.state, this.backupStatusLoader});

  @override
  State<BackupExportPage> createState() => _BackupExportPageState();
}

class _BackupExportPageState extends State<BackupExportPage> {
  AppState get s => widget.state;

  bool _localExporting = false;
  bool _localImporting = false;
  bool _localListing = false;
  LocalBackupExportResult? _lastExport;
  LocalBackupRestoreResult? _lastRestore;
  List<LocalBackupFileInfo> _localFiles = <LocalBackupFileInfo>[];
  String? _localDir;

  @override
  void initState() {
    super.initState();
    _refreshLocalBackups();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _exportJson() async {
    try {
      final jsonText = await s.client.exportData(format: 'json');
      await Clipboard.setData(ClipboardData(text: jsonText));
      if (!mounted) return;
      _toast('已导出全量 JSON（${(jsonText.length / 1024).toStringAsFixed(1)} KB）并复制到剪贴板');
    } catch (e) {
      _toast('导出失败：$e');
    }
  }

  Future<void> _exportCsv() async {
    try {
      final csvText = await s.client.exportData(
        format: 'csv',
        resource: 'transactions',
      );
      await Clipboard.setData(ClipboardData(text: csvText));
      if (!mounted) return;
      _toast('已导出个人账单 CSV（${csvText.length} 字符）并复制到剪贴板');
    } catch (e) {
      _toast('导出失败：$e');
    }
  }

  Future<void> _triggerSnapshot() async {
    try {
      final res = await s.client.triggerAdminBackup();
      if (!mounted) return;
      _toast('云端快照已生成：${res['file']}（${res['size_bytes']} B）');
    } catch (e) {
      _toast('备份失败：$e');
    }
  }

  // ===== v2.2 P0：本机完整备份 =====

  Future<void> _refreshLocalBackups() async {
    if (_localListing) return;
    setState(() => _localListing = true);
    try {
      final dir = await LocalBackupService.defaultBackupDirectory();
      final files = await LocalBackupService.listBackups(directory: dir);
      if (!mounted) return;
      setState(() {
        _localDir = dir;
        _localFiles = files;
        _localListing = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _localListing = false);
    }
  }

  Future<void> _exportLocalBackup() async {
    if (_localExporting) return;
    setState(() => _localExporting = true);
    try {
      final result = await LocalBackupService.exportToFile(s);
      if (!mounted) return;
      setState(() => _lastExport = result);
      _toast(
        result.inFlight
            ? '已导出本机备份（导出时仍有同步在进行，建议稍后重试）'
            : '已导出本机备份：${result.fileName}',
      );
      await _refreshLocalBackups();
    } catch (e) {
      _toast('本机备份导出失败：$e');
    } finally {
      if (mounted) setState(() => _localExporting = false);
    }
  }

  String _scopeMatchLabel(LocalBackupData backup) {
    final cur = s.accountScopeKey;
    final bak = backup.scopeKey;
    if (cur.isEmpty) {
      return bak.isEmpty
          ? '当前尚未确认账号：将按未分区数据恢复'
          : '当前尚未确认账号：数据将恢复到备份账号分区（下次同步确认后生效）';
    }
    if (cur == bak) return '账号一致：可恢复业务缓存/草稿/待发队列';
    final curParts = cur.split('|');
    final bakParts = bak.split('|');
    final sameAccount = curParts.length >= 3 &&
        bakParts.length >= 3 &&
        curParts.first == bakParts.first &&
        curParts.last == bakParts.last;
    if (sameAccount) return '同一账号、服务端实例不同：业务数据可导入，同步游标将清空后全量重建';
    return '当前账号与备份账号不同：仅恢复设置，业务数据不会导入';
  }

  Future<void> _previewAndImport(ParsedLocalBackup parsed) async {
    if (!parsed.valid || parsed.backup == null) {
      _toast(parsed.error ?? '备份校验失败，已拒绝导入');
      return;
    }
    if (_localImporting) return;
    final backup = parsed.backup!;
    final matchLabel = _scopeMatchLabel(backup);
    final counts = backup.counts;
    final countText = [
      '账 ${counts['transactions'] ?? 0}',
      '待办 ${counts['todos'] ?? 0}',
      '消息 ${counts['messages'] ?? 0}',
      '行程 ${counts['trips'] ?? 0}',
      '待同步 ${counts['outbox_pending'] ?? 0}',
      '失败 ${counts['outbox_failed'] ?? 0}',
      '聊天待发 ${backup.chatQueueCount}',
    ].join(' / ');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: const Text('导入本机备份？'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('校验：通过（SHA-256 ${(parsed.checksum ?? '').length > 12 ? parsed.checksum!.substring(0, 12) : parsed.checksum ?? ''}…）',
                    style: const TextStyle(fontSize: 13)),
                Text('导出时间：${backup.exportedAt}', style: const TextStyle(fontSize: 13)),
                Text(
                  'App 版本：备份 v${backup.appVersion.isEmpty ? '未知' : backup.appVersion}，当前 v$kAppVersion',
                  style: const TextStyle(fontSize: 13),
                ),
                Text('备份账号：${backup.memberLabel}', style: const TextStyle(fontSize: 13)),
                Text('当前账号：${s.accountScopeKey.isEmpty ? '未确认' : s.accountScopeKey}',
                    style: const TextStyle(fontSize: 13)),
                const SizedBox(height: 6),
                Text(matchLabel, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.primary)),
                const SizedBox(height: 6),
                Text('备份内容：$countText，设置 ${backup.settings.length} 项，附件 ${backup.media.length} 个',
                    style: const TextStyle(fontSize: 12.5, height: 1.45)),
                if (backup.mediaSkipped.isNotEmpty)
                  Text('导出时跳过附件 ${backup.mediaSkipped.length} 个（超限或文件缺失）',
                      style: TextStyle(fontSize: 12.5, color: cs.error)),
                const SizedBox(height: 10),
                const Text('恢复说明', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                const SizedBox(height: 4),
                const Text(
                  '· 设置恢复：主题/字号/地区/首页与功能开关（不含 API Key）；\n'
                  '· 缓存/草稿/待发恢复到本机：本机较新的待发项与草稿优先，备份独有项补回；\n'
                  '· 已确认项目不重发（导入后先对账：服务端已有相同版本直接出队，冲突项标记失败不覆盖）；\n'
                  '· 当前账号不同的业务数据不会导入；\n'
                  '· 导入后建议联网同步对账，缺失项会继续补发。',
                  style: TextStyle(fontSize: 12.5, height: 1.5),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              key: const ValueKey('backup_v22_import_cancel'),
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('backup_v22_import_local'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('导入此备份'),
            ),
          ],
        );
      },
    );
    if (ok != true) return;
    await _runRestore(backup, sourceLabel: parsed.path ?? '本机备份');
  }

  Future<void> _runRestore(LocalBackupData backup, {required String sourceLabel}) async {
    if (_localImporting) return;
    setState(() => _localImporting = true);
    try {
      final res = await s.restoreLocalBackup(backup, reconcileWithServer: true);
      if (!mounted) return;
      setState(() => _lastRestore = res);
      _toast('导入完成');
      await _showRestoreResult(res);
      await _refreshLocalBackups();
    } catch (e) {
      _toast('导入失败：$e');
    } finally {
      if (mounted) setState(() => _localImporting = false);
    }
  }

  Future<void> _showRestoreResult(LocalBackupRestoreResult res) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final r = res.reconcile;
        return AlertDialog(
          title: const Text('导入结果'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (res.accountMismatch)
                  Text('当前账号与备份账号不同：仅恢复设置，业务数据未导入。',
                      style: TextStyle(fontSize: 13, color: cs.error, height: 1.45)),
                Text('设置恢复：${res.settingsCount} 项', style: const TextStyle(fontSize: 13)),
                if (!res.accountMismatch) ...[
                  Text('缓存键恢复：${res.scopedPrefsRestored} 项', style: const TextStyle(fontSize: 13)),
                  Text('发件箱：补回 ${res.outboxRestored} 条，保留本机 ${res.outboxKeptCurrent} 条',
                      style: const TextStyle(fontSize: 13)),
                  Text('聊天待发：补回 ${res.chatQueueRestored} 条，保留本机 ${res.chatQueueKeptCurrent} 条',
                      style: const TextStyle(fontSize: 13)),
                  Text('草稿：补回 ${res.draftsRestored} 条，保留本机 ${res.draftsKeptCurrent} 条',
                      style: const TextStyle(fontSize: 13)),
                  Text('附件恢复：${res.mediaRestored} 个（失败 ${res.mediaFailed}）',
                      style: const TextStyle(fontSize: 13)),
                  if (res.mediaSkipped.isNotEmpty)
                    Text('跳过附件 ${res.mediaSkipped.length} 个', style: const TextStyle(fontSize: 13)),
                  if (res.cursorCleared)
                    const Text('备份实例与当前服务端不同：同步游标已清空，下次同步全量重建',
                        style: TextStyle(fontSize: 13)),
                ],
                if (r != null) ...[
                  const SizedBox(height: 8),
                  Text(r.summary, style: const TextStyle(fontSize: 12.5, height: 1.45)),
                  if (res.deferredOffline)
                    const Text('离线或尚未确认账号：对账延后，待发队列原样保留，联网同步后自动补发。',
                        style: TextStyle(fontSize: 12.5)),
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
        );
      },
    );
  }

  Future<void> _importFromPathDialog() async {
    final controller = TextEditingController();
    final path = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('按路径导入本机备份'),
        content: TextField(
          key: const ValueKey('backup_v22_import_path_field'),
          controller: controller,
          decoration: InputDecoration(
            labelText: '备份文件路径',
            hintText: _localDir == null ? '/path/to/lifeos_local_backup_*.json' : '$_localDir${Platform.pathSeparator}lifeos_local_backup_*.json',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('backup_v22_import_path_load'),
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('读取并校验'),
          ),
        ],
      ),
    );
    if (path == null || path.isEmpty) return;
    final parsed = await LocalBackupService.readBackupFile(path);
    await _previewAndImport(parsed);
  }

  Future<void> _showFileDetails(LocalBackupFileInfo info) async {
    if (!info.valid) {
      _toast(info.error ?? '备份文件已损坏，无法导入');
      return;
    }
    final parsed = await LocalBackupService.readBackupFile(info.path);
    if (!parsed.valid) {
      _toast(parsed.error ?? '备份校验失败，已拒绝导入');
      await _refreshLocalBackups();
      return;
    }
    await _previewAndImport(parsed);
  }

  Future<void> _copyChecksum(LocalBackupExportResult res) async {
    await Clipboard.setData(ClipboardData(text: res.checksum));
    _toast('校验和已复制');
  }

  Widget _buildLocalBackupSection(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final last = _lastExport;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SettingsSectionLabel('本机完整备份（换机/迁移前）'),
        SettingsCard(
          padding: const EdgeInsets.all(16),
          children: [
            Text('本机完整备份', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            const SettingsNote(
              '导出到本机文件的完整快照：设置、草稿、待发队列、未同步附件与版本清单，附 SHA-256 校验。'
              '不含 API Key；换机/重装后通过下方列表校验并导入。',
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  key: const ValueKey('backup_v22_export_local'),
                  onPressed: (_localExporting || _localImporting)
                      ? null
                      : _exportLocalBackup,
                  icon: _localExporting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.save_alt, size: 18),
                  label: Text(_localExporting ? '正在导出…' : '导出本机完整备份'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('backup_v22_refresh_local'),
                  onPressed: (_localListing || _localImporting)
                      ? null
                      : _refreshLocalBackups,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('刷新本机备份列表'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('backup_v22_import_path'),
                  onPressed: _localImporting ? null : _importFromPathDialog,
                  icon: const Icon(Icons.folder_open, size: 18),
                  label: const Text('按路径导入'),
                ),
              ],
            ),
            if (last != null) ...[
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (last.inFlight)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          '导出时仍有同步在进行，建议稍后重试（已记录指纹用于判断是否过期）',
                          style: TextStyle(fontSize: 12.5, color: cs.error),
                        ),
                      ),
                    Text(
                      last.summary,
                      key: const ValueKey('backup_v22_export_summary'),
                      style: const TextStyle(fontSize: 12.5, height: 1.45),
                    ),
                    SelectableText(
                      last.filePath,
                      style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                    ),
                    if (last.mediaSkipped.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          '已跳过附件 ${last.mediaSkipped.length} 个（超限或文件缺失），这些附件未随备份导出',
                          style: TextStyle(fontSize: 12.5, color: cs.error),
                        ),
                      ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Expanded(
                          child: SelectableText(
                            'SHA-256：${last.checksum}',
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              height: 1.4,
                            ),
                          ),
                        ),
                        TextButton(
                          key: const ValueKey('backup_v22_copy_checksum'),
                          onPressed: () => _copyChecksum(last),
                          child: const Text('复制'),
                        ),
                      ],
                    ),
                    Text(
                      '一致性指纹：${last.dataChangeTick} · 待同步 ${last.outboxCounts['pending'] ?? 0} / 失败 ${last.outboxCounts['failed'] ?? 0}',
                      style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _localDir == null ? '本机备份文件' : '本机备份文件（$_localDir）',
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                ),
                if (_localListing)
                  Icon(
                    Icons.hourglass_top,
                    size: 14,
                    color: cs.onSurfaceVariant,
                  ),
              ],
            ),
            const SizedBox(height: 4),
            if (_localFiles.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  _localListing ? '正在读取本机备份…' : '目录中暂无本机备份文件',
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                ),
              )
            else
              Column(
                children: [
                  for (final info in _localFiles)
                    ListTile(
                      key: ValueKey('backup_v22_file_${info.fileName}'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: Icon(
                        info.valid ? Icons.description_outlined : Icons.warning_amber_rounded,
                        color: info.valid ? cs.primary : cs.error,
                        size: 20,
                      ),
                      title: Text(
                        info.fileName,
                        style: const TextStyle(fontSize: 13),
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        info.valid
                            ? '${info.exportedAt ?? '时间未知'} · ${info.sizeLabel} · '
                                'v${(info.appVersion ?? '').isEmpty ? '?' : info.appVersion} · '
                                '${(info.memberName ?? '').isEmpty ? (info.memberId ?? '未确认账号') : info.memberName}'
                                '${info.mediaCount > 0 ? ' · 附件 ${info.mediaCount}' : ''}'
                            : '${info.error ?? '已损坏'}（不可导入）',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: info.valid ? cs.onSurfaceVariant : cs.error,
                        ),
                      ),
                      trailing: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: (info.valid ? cs.primary : cs.error).withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          info.valid ? '校验通过' : '损坏/不兼容',
                          style: TextStyle(
                            fontSize: 11,
                            color: info.valid ? cs.primary : cs.error,
                          ),
                        ),
                      ),
                      onTap: _localImporting ? null : () => _showFileDetails(info),
                    ),
                ],
              ),
            const SizedBox(height: 8),
            const SettingsNote(
              '导入前会展示备份清单（导出时间、版本、账号、校验状态）并要求确认；'
              '当前账号不同的业务数据不会导入；导入后先对账，已确认项目不重发，未确认项可找回补发。',
            ),
            if (_lastRestore != null) ...[
              const SizedBox(height: 8),
              Text(
                '最近一次导入：${_lastRestore!.summary}',
                key: const ValueKey('backup_v22_restore_summary'),
                style: const TextStyle(fontSize: 12, height: 1.45),
              ),
            ],
          ],
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        return SettingsScaffold(
          title: '数据备份与导出',
          children: [
            Card(color:Theme.of(context).colorScheme.primaryContainer,child:ListTile(
                leading:const Icon(Icons.cloud_done_outlined),title:Text(s.isSyncing?'同步中':'最近同步 · ${s.lastSyncTime??'暂无记录'}'),
                subtitle:Text('待上传 ${s.pendingOutboxCount} · 失败 ${s.failedOutboxCount}'),trailing:const Icon(Icons.chevron_right),
                onTap:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>VersionSyncDiagnosticsPage(state:s))))),
              const SettingsSectionLabel('导出与备份'),
            SettingsCard(
              padding: const EdgeInsets.all(16),
              children: [
                Text(
                  '数据导出与备份',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 6),
                const SettingsNote(
                  '仅导出当前账号可见数据；服务端每日 03:00 自动执行 VACUUM INTO 备份（保留 14 份）。',
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('profile_v18_export_json'),
                      onPressed: s.isConfigured ? _exportJson : null,
                      icon: const Icon(Icons.data_object, size: 18),
                      label: const Text('导出 JSON'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('profile_v18_export_csv'),
                      onPressed: s.isConfigured ? _exportCsv : null,
                      icon: const Icon(Icons.table_chart_outlined, size: 18),
                      label: const Text('导出账单 CSV'),
                    ),
                    if (s.isAdmin)
                      FilledButton.tonalIcon(
                        key: const ValueKey('profile_v18_cloud_snapshot'),
                        onPressed: s.isConfigured ? _triggerSnapshot : null,
                        icon: const Icon(Icons.backup_outlined, size: 18),
                        label: const Text('立即云端快照'),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                SettingsNote(
                  s.isConfigured
                      ? '导出内容会复制到系统剪贴板，请自行粘贴保存到安全的位置。'
                      : '尚未连接服务器，连接并同步后才可导出数据。',
                ),
              ],
            ),
            const SizedBox(height: 8),
            const SettingsSectionLabel('服务端备份状态（§13.1）'),
            SettingsCard(
              padding: const EdgeInsets.all(14),
              children: [
                ServerBackupStatusCard(
                  isAdmin: s.isAdmin,
                  configured: s.isConfigured,
                  loader: widget.backupStatusLoader,
                ),
              ],
            ),
            const SizedBox(height: 8),
            _buildLocalBackupSection(context),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote('导出不会修改或删除任何数据；云端快照仅管理员可触发，服务器上的历史快照会按保留策略自动轮换。'),
            ),
          ],
        );
      },
    );
  }
}
