// v1.6 §13.1 客户端备份状态卡片：读取 `/api/admin/backup`（仅管理员）。
//
// - 管理员：展示有效保留份数与来源、备份目录、最近成功并校验的备份（名称/时间）、
//   下次计划与显式时区（默认 Asia/Shanghai）、份数；旧服务端/失败时降级提示。
// - 普通成员：只显示「服务端备份状态需管理员查看」（与失败/未知分开，不制造故障错觉）。
import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/admin_ops_service.dart';
import '../../services/admin_service.dart' show formatAdminBytes, formatAdminTime;
import '../settings/settings_ui.dart';

class ServerBackupStatusCard extends StatefulWidget {
  const ServerBackupStatusCard({
    super.key,
    required this.isAdmin,
    required this.configured,
    this.ops,
    this.loader,
  });

  final bool isAdmin;
  final bool configured;

  /// 测试注入：缺省使用读取 SharedPreferences 的 [AdminOpsService]。
  final AdminOpsService? ops;

  /// 测试注入：直接返回备份状态（优先于 [ops]）。
  final Future<ServerBackupStatus> Function()? loader;

  @override
  State<ServerBackupStatusCard> createState() => _ServerBackupStatusCardState();
}

class _ServerBackupStatusCardState extends State<ServerBackupStatusCard> {
  ServerBackupStatus? _status;
  String? _error;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    if (widget.isAdmin) unawaited(_load());
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final loader = widget.loader;
      ServerBackupStatus status;
      if (loader != null) {
        status = await loader();
      } else if (!widget.configured) {
        throw AdminOpsApiException(0, '未连接服务器：连接后可查看服务端备份状态');
      } else {
        final ops = widget.ops ?? AdminOpsService();
        status = await ops.getServerBackupStatus();
      }
      if (!mounted) return;
      setState(() {
        _status = status;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final msg = e is AdminOpsApiException ? e.message : e.toString();
      setState(() {
        _loading = false;
        _error = msg;
      });
    }
  }

  Widget _row(BuildContext context, String label, String value, {Key? valueKey}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 86,
            child: Text(label, style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
          ),
          Expanded(
            child: Text(
              value,
              key: valueKey,
              style: const TextStyle(fontSize: 12.5, height: 1.45),
            ),
          ),
        ],
      ),
    );
  }

  String _lastBackupText(ServerBackupStatus s) {
    final last = s.lastBackup;
    if (last == null) {
      final successAt = s.lastAttempt?.successAt ?? '';
      if (successAt.isNotEmpty) return '最近成功：${formatAdminTime(successAt)}（暂无批次明细）';
      return '暂无成功校验的备份记录';
    }
    final parts = <String>[
      last.name.isEmpty ? '未命名批次' : last.name,
      if (last.createdAt.isNotEmpty) formatAdminTime(last.createdAt),
      formatAdminBytes(last.sizeBytes),
      last.isVerified ? '校验通过' : '未校验/校验未通过',
    ];
    return parts.join(' · ');
  }

  String _nextRunText(ServerBackupStatus s) {
    final tz = s.timezone.isEmpty ? 'Asia/Shanghai' : s.timezone;
    if (s.nextRunLocal.isNotEmpty) return '${s.nextRunLocal}（时区 $tz）';
    if (s.nextRunAt.isNotEmpty) return '${formatAdminTime(s.nextRunAt)}（时区 $tz）';
    return '下次计划未知（时区 $tz）';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (!widget.isAdmin) {
      return Column(
        key: const ValueKey('server_backup_status_card'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.cloud_outlined, size: 18, color: cs.onSurfaceVariant),
              const SizedBox(width: 6),
              const Text(
                '服务端备份状态',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '服务端备份状态需管理员查看 / 未知（不影响本机备份与导出）',
            key: const ValueKey('server_backup_member_notice'),
            style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurfaceVariant),
          ),
        ],
      );
    }
    final s = _status;
    return Column(
      key: const ValueKey('server_backup_status_card'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.cloud_done_outlined, size: 18, color: cs.primary),
            const SizedBox(width: 6),
            const Expanded(
              child: Text(
                '服务端备份状态',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
              ),
            ),
            if (_loading)
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              IconButton(
                key: const ValueKey('server_backup_refresh'),
                tooltip: '刷新服务端备份状态',
                visualDensity: VisualDensity.compact,
                onPressed: _load,
                icon: const Icon(Icons.refresh_rounded, size: 18),
              ),
          ],
        ),
        if (_error != null) ...[
          const SizedBox(height: 4),
          Text(
            '服务端备份状态暂不可用（旧版服务端或未开放）：$_error',
            key: const ValueKey('server_backup_error'),
            style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          OutlinedButton(
            key: const ValueKey('server_backup_retry'),
            onPressed: _loading ? null : _load,
            style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
            child: const Text('重试'),
          ),
        ] else if (s == null)
          Text(
            _loading ? '正在读取服务端备份状态…' : '尚未读取服务端备份状态',
            key: const ValueKey('server_backup_loading'),
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
          )
        else ...[
          const SizedBox(height: 6),
          _row(
            context,
            '有效保留份数',
            '${s.effectiveKeep} 份（来源：${s.keepSourceLabel}）'
                '${s.effectiveKeep != 7 ? ' · 新实例默认 7 份' : ''}',
            valueKey: const ValueKey('server_backup_keep'),
          ),
          _row(
            context,
            '备份目录',
            s.backupDir.isEmpty ? '—' : s.backupDir,
            valueKey: const ValueKey('server_backup_dir'),
          ),
          _row(
            context,
            '最近成功校验',
            _lastBackupText(s),
            valueKey: const ValueKey('server_backup_last'),
          ),
          _row(
            context,
            '下次计划',
            _nextRunText(s),
            valueKey: const ValueKey('server_backup_next'),
          ),
          _row(
            context,
            '现有份数',
            '${s.count} 份${s.schedule.isEmpty ? '' : ' · 计划 ${s.schedule}'}',
            valueKey: const ValueKey('server_backup_count'),
          ),
        ],
        const SizedBox(height: 6),
        const SettingsNote(
          '保留份数从有效配置读取：新实例默认 7 份，已有 14 份配置不主动缩减；'
          '定时任务时区 Asia/Shanghai。',
        ),
      ],
    );
  }
}
