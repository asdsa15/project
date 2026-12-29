// LifeOS v1.8.1 §2.4：管理员控制台（仅管理员可见 / 可用的治理聚合页）。
//
// 三个分区（TabBar）：
//  1. 成员与密钥：总览摘要 + 成员列表（在线点 / 最近活跃 / 角色徽标）+ 停用/恢复、重置 Key、
//     按成员配额设置 + 新增成员（明文 API Key 仅显示一次，可复制）；
//  2. AI 模型与配额：入口跳转 LlmAdminPage（完整页面，不内嵌避免嵌套 Scaffold）+
//     近 7 天全员 Token 消耗摘要（不含对话正文）+ 按成员配额快捷列表；
//  3. 数据备份与系统健康：SQLite 体积 / 附件占用 / 近 7 天 Token / 最近备份校验状态卡片 +
//     一键触发备份 + 最近备份记录列表 + 查看回收站（复用现有 RecycleBinPage）。
//
// 权限：非管理员（state.isAdmin == false）只显示「仅管理员可访问」占位，不发起任何请求。
// 服务：默认使用 AdminService()（读取 SharedPreferences 的 server_url / api_key）；
// 测试可注入 fake AdminService。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/admin_ops_service.dart';
import '../services/admin_service.dart';
import '../services/announcement_service.dart';
import '../utils/announcement_utils.dart';
import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../widgets/announcement_banner.dart';
import 'admin/admin_audit_page.dart';
import 'admin/admin_diagnostics_page.dart';
import 'admin/admin_elevation_page.dart';
import 'admin/admin_weekly_report_page.dart';
import 'llm_admin_page.dart';
import 'recycle_bin_page.dart';
import 'settings/family_feedback_inbox_page.dart';

class AdminConsolePage extends StatefulWidget {
  const AdminConsolePage({
    super.key,
    required this.state,
    this.service,
    this.opsService,
    this.elevationStore,
    this.initialTabIndex = 0,
  });

  final AppState state;

  /// 测试注入：缺省使用 [AdminService.instance] 的独立实例（现读 SharedPreferences）。
  final AdminService? service;

  /// 测试注入：v1.6 管理员运维服务（提权/审计/诊断/意见箱/周报/实验/备份状态）。
  final AdminOpsService? opsService;

  /// 测试注入：提权会话存储（缺省进程内单例 [AdminElevationStore.instance]）。
  final AdminElevationStore? elevationStore;

  /// 初始 Tab 索引（0 成员 / 1 AI 配额 / 2 备份 / 3 公告 / 4 运维）。
  final int initialTabIndex;

  @override
  State<AdminConsolePage> createState() => _AdminConsolePageState();
}

/// 新增成员对话框返回值。
typedef _NewMemberDraft = ({String name, String role});

/// 配额对话框返回值。
typedef _QuotaDraft = ({int? windowTokenLimit, bool allowByok});

class _AdminConsolePageState extends State<AdminConsolePage>
    with SingleTickerProviderStateMixin {
  late final AdminService _service;
  late final bool _ownsService;
  late final AdminOpsService _ops;
  late final bool _ownsOps;
  late final AdminElevationStore _elevationStore;
  late final TabController _tab;

  bool _loading = true;
  String? _error;
  AdminOverview? _overview;
  List<AdminMember> _members = const <AdminMember>[];
  List<AdminBackup> _backups = const <AdminBackup>[];
  String? _backupsError;
  bool _triggeringBackup = false;
  bool _creatingMember = false;
  final Set<String> _busyMembers = <String>{};
  List<Announcement> _announcements = const <Announcement>[];
  String? _announcementsError;
  bool _savingAnnouncement = false;

  // v1.6 治理与运维（提权/诊断摘要/功能实验范围）。
  AdminDiagnosticsSnapshot? _opsSnapshot;
  String? _opsError;
  List<FeatureExperiment> _experiments = const <FeatureExperiment>[];
  bool _experimentsLoaded = false;
  bool _experimentsLoading = false;
  String? _experimentsError;
  final Map<String, String> _scopeDrafts = <String, String>{};
  final Map<String, Set<String>> _memberDrafts = <String, Set<String>>{};
  final Set<String> _experimentBusy = <String>{};
  final Set<String> _expandedExperiments = <String>{};
  final Set<String> _unverifiedExperiments = <String>{};
  bool _legacyExperimentsExpanded = false;
  int _experimentsReqSeq = 0;
  String _accountFingerprint = '';

  bool get _isAdmin => widget.state.isAdmin;

  String _currentAccountFingerprint() {
    final mid = (widget.state.currentMember?['id'] ?? '').toString().trim();
    final url = widget.state.serverUrl.trim();
    final key = widget.state.apiKey.trim();
    return '$url|$key|$mid';
  }

  @override
  void initState() {
    super.initState();
    final injected = widget.service;
    _service = injected ?? AdminService();
    _ownsService = injected == null;
    _ops = widget.opsService ?? AdminOpsService();
    _ownsOps = widget.opsService == null;
    _elevationStore = widget.elevationStore ?? AdminElevationStore.instance;
    final initialTab = widget.initialTabIndex.clamp(0, 4);
    _tab = TabController(length: 5, vsync: this, initialIndex: initialTab);
    _tab.addListener(_onTabChanged);
    _accountFingerprint = _currentAccountFingerprint();
    widget.state.addListener(_onAppStateChanged);
    if (_isAdmin) {
      _loading = true;
      unawaited(_fetchAll());
      if (initialTab == 4) {
        unawaited(_fetchOps());
        unawaited(_loadExperiments());
      }
    } else {
      _loading = false;
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_onAppStateChanged);
    _tab.removeListener(_onTabChanged);
    _tab.dispose();
    if (_ownsService) _service.close();
    if (_ownsOps) _ops.close();
    super.dispose();
  }

  void _onAppStateChanged() {
    final next = _currentAccountFingerprint();
    if (next == _accountFingerprint) return;
    _accountFingerprint = next;
    _experimentsReqSeq++;
    if (!mounted) return;
    setState(() {
      _opsSnapshot = null;
      _opsError = null;
      _experiments = const <FeatureExperiment>[];
      _experimentsLoaded = false;
      _experimentsLoading = false;
      _experimentsError = null;
      _scopeDrafts.clear();
      _memberDrafts.clear();
      _experimentBusy.clear();
      _expandedExperiments.clear();
      _unverifiedExperiments.clear();
    });
    if (_isAdmin && _tab.index == 4) {
      unawaited(_fetchOps());
      unawaited(_loadExperiments());
    }
  }

  void _onTabChanged() {
    if (mounted) setState(() {});
    if (_tab.index == 4 && _isAdmin) {
      if (_opsSnapshot == null && _opsError == null) unawaited(_fetchOps());
      if (!_experimentsLoaded && !_experimentsLoading) unawaited(_loadExperiments());
    }
  }

  // ---------------------------------------------------------------------------
  // 数据加载
  // ---------------------------------------------------------------------------

  Future<void> _loadAll() async {
    if (!_isAdmin) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    await _fetchAll();
  }

  Future<void> _fetchAll() async {
    try {
      final overview = await _service.getOverview();
      final members = await _service.listMembers();
      var backups = const <AdminBackup>[];
      String? backupsError;
      try {
        backups = await _service.listBackups();
      } catch (e) {
        backupsError = _messageOf(e);
      }
      var announcements = _announcements;
      String? announcementsError;
      try {
        announcements = await _service.listAnnouncements();
        announcementsError = null;
      } catch (e) {
        announcementsError = _messageOf(e);
      }
      if (!mounted) return;
      setState(() {
        _overview = overview;
        _members = members;
        _backups = backups;
        _backupsError = backupsError;
        _announcements = announcements;
        _announcementsError = announcementsError;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _messageOf(e);
        _loading = false;
      });
    }
  }

  /// 动作完成后的静默刷新：不切 loading，不清空旧数据；失败保留当前画面。
  Future<void> _refreshQuiet() async {
    try {
      final overview = await _service.getOverview();
      final members = await _service.listMembers();
      var backups = _backups;
      String? backupsError = _backupsError;
      try {
        backups = await _service.listBackups();
        backupsError = null;
      } catch (e) {
        backupsError = _messageOf(e);
      }
      var announcements = _announcements;
      String? announcementsError = _announcementsError;
      try {
        announcements = await _service.listAnnouncements();
        announcementsError = null;
      } catch (e) {
        announcementsError = _messageOf(e);
      }
      if (!mounted) return;
      setState(() {
        _overview = overview;
        _members = members;
        _backups = backups;
        _backupsError = backupsError;
        _announcements = announcements;
        _announcementsError = announcementsError;
      });
    } catch (_) {
      // 保留旧数据；动作本身已给出反馈。
    }
  }

  String _messageOf(Object e) {
    if (e is AdminApiException) return e.message;
    final raw = e.toString();
    return raw.startsWith('Exception: ') ? raw.substring(11) : raw;
  }

  void _snack(String text) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 3),
        ),
      );
  }

  // ---------------------------------------------------------------------------
  // v1.6 治理与运维：诊断摘要 / 功能实验范围 / 页面入口
  // ---------------------------------------------------------------------------

  Future<void> _fetchOps() async {
    try {
      final snap = await _ops.fetchDiagnostics(elevationId: _elevationStore.session?.id);
      if (!mounted) return;
      setState(() {
        _opsSnapshot = snap;
        _opsError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _opsSnapshot = null;
        _opsError = _messageOf(e);
      });
    }
  }

  bool _setsEqual(Set<String> a, Set<String> b) =>
      a.length == b.length && a.containsAll(b);

  bool _isExperimentDirty(FeatureExperiment e) {
    final draftScope = _scopeDrafts[e.id] ?? (e.scopeKnown ? e.scope : '');
    if (draftScope.isEmpty) return false;
    final baselineScope = e.scopeKnown ? e.scope : '';
    if (draftScope != baselineScope) return true;
    if (draftScope == 'selected') {
      final draftMembers = _memberDrafts[e.id] ?? e.memberIds.toSet();
      if (!_setsEqual(draftMembers, e.memberIds.toSet())) return true;
    }
    return false;
  }

  Future<void> _loadExperiments({bool preserveOtherDrafts = false, String? resetDraftForId}) async {
    if (_experimentsLoading && !preserveOtherDrafts) return;
    final seq = ++_experimentsReqSeq;
    final fp = _accountFingerprint;
    setState(() => _experimentsLoading = true);
    try {
      final list = await _ops.listExperiments();
      if (!mounted || seq != _experimentsReqSeq || fp != _accountFingerprint) return;
      final prevDirtyIds = <String>{};
      if (preserveOtherDrafts) {
        for (final prev in _experiments) {
          if (prev.id != resetDraftForId && _isExperimentDirty(prev)) {
            prevDirtyIds.add(prev.id);
          }
        }
      }
      setState(() {
        _experiments = list;
        _experimentsLoaded = true;
        _experimentsLoading = false;
        _experimentsError = null;
        if (resetDraftForId != null) {
          _unverifiedExperiments.remove(resetDraftForId);
        } else if (!preserveOtherDrafts) {
          _unverifiedExperiments.clear();
        }
        final nextScopes = <String, String>{};
        final nextMembers = <String, Set<String>>{};
        for (final item in list) {
          if (preserveOtherDrafts && prevDirtyIds.contains(item.id)) {
            nextScopes[item.id] = _scopeDrafts[item.id] ?? (item.scopeKnown ? item.scope : '');
            nextMembers[item.id] = Set<String>.of(_memberDrafts[item.id] ?? item.memberIds.toSet());
          } else {
            nextScopes[item.id] = item.scopeKnown ? item.scope : '';
            nextMembers[item.id] = item.memberIds.toSet();
          }
        }
        _scopeDrafts
          ..clear()
          ..addAll(nextScopes);
        _memberDrafts
          ..clear()
          ..addAll(nextMembers);
      });
    } catch (e) {
      if (!mounted || seq != _experimentsReqSeq || fp != _accountFingerprint) return;
      setState(() {
        _experimentsLoading = false;
        _experimentsLoaded = true;
        if (!preserveOtherDrafts) {
          _experimentsError = _messageOf(e);
        }
      });
      if (preserveOtherDrafts) rethrow;
    }
  }

  Future<void> _saveExperiment(FeatureExperiment e) async {
    if (_experimentBusy.contains(e.id)) return;
    final scope = _scopeDrafts[e.id] ?? (e.scopeKnown ? e.scope : '');
    final memberIds = (_memberDrafts[e.id] ?? <String>{}).toList(growable: false);
    if (scope.isEmpty) {
      _snack('请先选择一个生效范围');
      return;
    }
    if (scope == 'selected' && memberIds.isEmpty) {
      _snack('选择「指定成员」时至少勾选一名成员');
      return;
    }
    final fp = _accountFingerprint;
    setState(() => _experimentBusy.add(e.id));
    try {
      final updated = await _ops.updateExperiment(e.id, scope: scope, memberIds: memberIds);
      if (!mounted || fp != _accountFingerprint) return;
      setState(() {
        _experiments = <FeatureExperiment>[
          for (final x in _experiments)
            if (x.id == e.id)
              x.copyWith(
                scope: updated.scope,
                memberIds: updated.memberIds,
                configured: true,
                scopeKnown: updated.scopeKnown,
                updatedBy: updated.updatedBy.isNotEmpty ? updated.updatedBy : x.updatedBy,
                updatedAt: updated.updatedAt.isNotEmpty ? updated.updatedAt : x.updatedAt,
              )
            else
              x,
        ];
        _scopeDrafts[e.id] = updated.scope;
        _memberDrafts[e.id] = updated.memberIds.toSet();
      });
      try {
        await _loadExperiments(preserveOtherDrafts: true, resetDraftForId: e.id);
        if (!mounted || fp != _accountFingerprint) return;
        setState(() => _experimentBusy.remove(e.id));
        _snack('已保存「${e.displayLabel}」实验范围：${FeatureExperiment.scopeLabel(updated.scope)}');
      } catch (_) {
        if (!mounted || fp != _accountFingerprint) return;
        setState(() {
          _experimentBusy.remove(e.id);
          _unverifiedExperiments.add(e.id);
        });
        _snack('已提交，待核实：回读最新生效状态失败，请稍后刷新');
      }
    } catch (err) {
      if (!mounted || fp != _accountFingerprint) return;
      setState(() => _experimentBusy.remove(e.id));
      _snack(_messageOf(err));
    }
  }

  void _openAdminPage(Widget page) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  String _opsSummaryText(AdminDiagnosticsSnapshot s) {
    final lines = <String>[];
    lines.add(
      '状态 ${s.status.isEmpty ? '未知' : s.status} · 版本 ${s.version.isEmpty ? '—' : s.version}'
      '${s.members == null ? '' : ' · 成员 ${s.members}'}'
      '${s.uptimeMs == null ? '' : ' · 运行 ${(s.uptimeMs! / 3600000).toStringAsFixed(1)} 小时'}',
    );
    lines.add(
      '数据库 ${formatAdminBytes(s.dbSizeBytes)} · 附件 ${formatAdminBytes(s.uploadsSizeBytes)} · '
      '磁盘可用 ${formatAdminBytes(s.diskFreeBytes)} / ${formatAdminBytes(s.diskTotalBytes)}',
    );
    lines.add(
      '失败资源：${s.failedResources.isEmpty ? '无' : '${s.failedResources.length} 项（${s.failedResources.take(5).join('、')}）'}'
      '${s.errorCount == null ? '' : ' · 错误数 ${s.errorCount}'}',
    );
    lines.add(
      '慢接口：${s.slowRoutes.isEmpty ? '—' : s.slowRoutes.take(3).map((r) => r.label).join('；')}',
    );
    lines.add(
      '支付：${s.paymentTotal == null && s.paymentFailed == null ? '—' : '总 ${s.paymentTotal ?? '—'} / 失败 ${s.paymentFailed ?? '—'} / 解析失败 ${s.paymentParseFailed ?? '—'}'}'
      ' · AI：${s.aiTokens7d == null ? '—' : '7 天 Token ${formatAdminCount(s.aiTokens7d)}'}'
      '${s.aiDegradations == null ? '' : ' · 降级 ${s.aiDegradations}'}',
    );
    final backup = s.backup;
    final last = s.lastBackup ?? backup?.lastBackup;
    lines.add(
      '备份：${last != null ? '${last.name.isEmpty ? '最近批次' : last.name} · ${formatAdminTime(last.createdAt)} · ${last.isVerified ? '校验通过' : '未校验'}' : (backup != null ? '保留 ${backup.effectiveKeep} 份 · 下次 ${backup.nextRunLocal.isEmpty ? formatAdminTime(backup.nextRunAt) : backup.nextRunLocal}（${backup.timezone}）' : '—')}',
    );
    lines.add(
      '意见箱：${s.feedbackTotal == null && s.feedbackPending == null ? '—' : '共 ${s.feedbackTotal ?? '—'} 条 / 待处理 ${s.feedbackPending ?? '—'}'}'
      '${s.scheduledJobs.isEmpty ? '' : ' · 定时任务 ${s.scheduledJobs.length} 个'}',
    );
    if (s.extra['express'] is Map) {
      final ex = Map<String, dynamic>.from(s.extra['express'] as Map);
      final configured = ex['configured'] == true;
      final exhausted = ex['quota_exhausted'] == true;
      final calls = ex['total_calls'] ?? 0;
      lines.add(
        !configured
            ? '快递接口：未配置 APPCODE（当前走网页兜底）'
            : exhausted
                ? '快递接口：⚠ 认证失败或额度已用完，请及时续费或更换 APPCODE'
                : '快递接口：已启用阿里云 V2（累计 $calls 次）',
      );
    }
    return lines.join('\n');
  }

  Widget _buildExperimentsSection(ColorScheme cs) {
    if (_experimentsLoading && _experiments.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Center(child: CircularProgressIndicator(key: ValueKey('admin-experiments-loading'))),
      );
    }
    if (_experimentsError != null) {
      return Container(
        key: const ValueKey('admin-experiments-error'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(kRadiusCard),
          border: Border.all(color: kCardBorder(cs)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '功能实验接口暂不可用（待核实 · 刷新）：$_experimentsError',
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
            OutlinedButton(
              key: const ValueKey('admin-experiments-retry'),
              onPressed: _loadExperiments,
              style: _compactButtonStyle,
              child: const Text('刷新'),
            ),
          ],
        ),
      );
    }
    if (_experiments.isEmpty) {
      return Container(
        key: const ValueKey('admin-experiments-empty'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(kRadiusCard),
          border: Border.all(color: kCardBorder(cs)),
        ),
        child: Text(
          '服务端未返回可配置的功能实验项',
          style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
        ),
      );
    }
    final writeItems = _experiments.where((e) => e.isWriteFeature).toList(growable: false);
    final legacyItems = _experiments.where((e) => !e.isWriteFeature).toList(growable: false);
    final showLegacyExpanded = writeItems.isEmpty || _legacyExperimentsExpanded;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (writeItems.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              '新增写入能力（未配置默认关闭）',
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
            ),
          ),
          for (final e in writeItems) ...[
            _buildExperimentCard(cs, e),
            const SizedBox(height: 8),
          ],
        ],
        if (legacyItems.isNotEmpty) ...[
          if (writeItems.isNotEmpty)
            InkWell(
              key: const ValueKey('admin-experiments-legacy-toggle'),
              borderRadius: BorderRadius.circular(10),
              onTap: () => setState(() => _legacyExperimentsExpanded = !_legacyExperimentsExpanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
                child: Row(
                  children: [
                    Icon(
                      showLegacyExpanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                      size: 18,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '存量能力（${legacyItems.length} 项，未配置默认开启）',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            ),
          if (showLegacyExpanded)
            for (final e in legacyItems) ...[
              _buildExperimentCard(cs, e),
              const SizedBox(height: 8),
            ],
        ],
      ],
    );
  }

  Widget _buildExperimentCard(ColorScheme cs, FeatureExperiment e) {
    final scope = _scopeDrafts[e.id] ?? (e.scopeKnown ? e.scope : '');
    final members = _memberDrafts[e.id] ?? e.memberIds.toSet();
    final busy = _experimentBusy.contains(e.id);
    final expanded = _expandedExperiments.contains(e.id);
    final dirty = _isExperimentDirty(e);
    final unverified = _unverifiedExperiments.contains(e.id);
    final canSave = !busy &&
        dirty &&
        scope.isNotEmpty &&
        (scope != 'selected' || members.isNotEmpty);

    final String statusText;
    if (unverified) {
      statusText = '已提交，待核实';
    } else if (!e.scopeKnown) {
      statusText = '待核实 · 刷新';
    } else {
      statusText = '${e.effectiveScopeLabel}　${e.selfStatusLabel}';
    }

    String? pendingTag;
    if (dirty) {
      pendingTag = scope == 'selected' ? '待保存 · ${members.length} 人' : '待保存';
    }

    return Container(
      key: ValueKey('admin-experiment-${e.id}'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: kCardBorder(cs)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            key: ValueKey('experiment-${e.id}-toggle'),
            borderRadius: BorderRadius.circular(8),
            onTap: () => setState(() {
              if (expanded) {
                _expandedExperiments.remove(e.id);
              } else {
                _expandedExperiments.add(e.id);
              }
            }),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                e.displayLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                              ),
                            ),
                            if (pendingTag != null) ...[
                              const SizedBox(width: 6),
                              Container(
                                key: ValueKey('experiment-${e.id}-pending'),
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                decoration: BoxDecoration(
                                  color: cs.secondaryContainer,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  pendingTag,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSecondaryContainer,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          statusText,
                          key: ValueKey('experiment-${e.id}-status'),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: (!e.scopeKnown || unverified)
                                ? kWarning
                                : (e.effectiveEnabled == false ? cs.onSurfaceVariant : cs.primary),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!e.scopeKnown || unverified)
                    TextButton(
                      key: ValueKey('experiment-${e.id}-refresh'),
                      style: _compactButtonStyle,
                      onPressed: _experimentsLoading ? null : () => _loadExperiments(),
                      child: const Text('刷新'),
                    ),
                  Icon(
                    expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                    size: 20,
                    color: cs.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            const SizedBox(height: 8),
            Text(
              '编号：${e.id}${e.updatedBy.isNotEmpty ? ' · 设置者：${e.updatedBy}' : ''}',
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
            ),
            if (e.description.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  e.description,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final sc in const ['off', 'self', 'selected', 'family'])
                  ChoiceChip(
                    key: ValueKey('experiment-${e.id}-scope-$sc'),
                    label: Text(sc == 'self' ? '仅设置者' : FeatureExperiment.scopeLabel(sc)),
                    selected: scope == sc,
                    visualDensity: VisualDensity.compact,
                    onSelected: busy
                        ? null
                        : (_) => setState(() => _scopeDrafts[e.id] = sc),
                  ),
              ],
            ),
            if (scope == 'selected' && _members.isNotEmpty) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final m in _members)
                    FilterChip(
                      key: ValueKey('experiment-${e.id}-member-${m.id}'),
                      label: Text(m.name.isEmpty ? m.id : m.name),
                      selected: members.contains(m.id),
                      visualDensity: VisualDensity.compact,
                      onSelected: busy
                          ? null
                          : (v) => setState(() {
                                final next = Set<String>.of(members);
                                if (v) {
                                  next.add(m.id);
                                } else {
                                  next.remove(m.id);
                                }
                                _memberDrafts[e.id] = next;
                              }),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '当前生效：${e.effectiveScopeLabel}${e.effectiveEnabled != null ? ' · ${e.selfStatusLabel}' : ''}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  key: ValueKey('experiment-${e.id}-save'),
                  onPressed: canSave ? () => _saveExperiment(e) : null,
                  style: _compactButtonStyle,
                  child: Text(busy ? '保存中…' : '保存范围'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGovernanceTab() {
    final cs = Theme.of(context).colorScheme;
    final snap = _opsSnapshot;
    return ListView(
      key: const ValueKey('admin-governance-tab'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(kRadiusCard),
            border: Border.all(color: kCardBorder(cs)),
          ),
          child: AdminElevationPanel(
            ops: _ops,
            store: _elevationStore,
            members: _members,
            currentMemberId: (widget.state.currentMember?['id'] ?? '').toString(),
          ),
        ),
        const SizedBox(height: 14),
        Text(
          '治理工具',
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 6),
        Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          color: cs.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(kRadiusCard),
            side: BorderSide(color: kCardBorder(cs)),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              ListTile(
                key: const ValueKey('admin-open-audit'),
                dense: true,
                leading: Icon(Icons.receipt_long_outlined, color: cs.primary),
                title: const Text('审计日志与导出', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                subtitle: const Text('按时间/模块/结果筛选 · 导出需 audit 提权', style: TextStyle(fontSize: 12)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _openAdminPage(AdminAuditPage(ops: _ops, store: _elevationStore)),
              ),
              Divider(height: 1, color: kCardBorder(cs)),
              ListTile(
                key: const ValueKey('admin-open-diagnostics'),
                dense: true,
                leading: Icon(Icons.monitor_heart_outlined, color: cs.primary),
                title: const Text('管理员诊断与 AI 问答', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                subtitle: const Text('服务端健康 · 慢接口 · 支付/AI/备份 · 只读 AI 诊断', style: TextStyle(fontSize: 12)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _openAdminPage(
                  AdminDiagnosticsPage(ops: _ops, store: _elevationStore, state: widget.state),
                ),
              ),
              Divider(height: 1, color: kCardBorder(cs)),
              ListTile(
                key: const ValueKey('admin-open-weekly'),
                dense: true,
                leading: Icon(Icons.event_note_outlined, color: cs.primary),
                title: const Text('每周维护报告', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                subtitle: const Text('确定性统计 + AI 建议 · 人工审阅 · 导出 · 不自动改动排期', style: TextStyle(fontSize: 12)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _openAdminPage(AdminWeeklyReportPage(ops: _ops)),
              ),
              Divider(height: 1, color: kCardBorder(cs)),
              ListTile(
                key: const ValueKey('admin-open-inbox'),
                dense: true,
                leading: Icon(Icons.inbox_outlined, color: cs.primary),
                title: const Text('家庭意见箱（全部）', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                subtitle: const Text('故障 · 想法 · 好用 · 希望更方便 · 审阅与私人备注', style: TextStyle(fontSize: 12)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _openAdminPage(FamilyFeedbackInboxPage(state: widget.state, ops: _ops)),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: Text(
                '服务端诊断摘要（只读）',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
              ),
            ),
            TextButton(
              key: const ValueKey('admin-ops-refresh'),
              style: _compactButtonStyle,
              onPressed: () {
                unawaited(_fetchOps());
                unawaited(_loadExperiments());
              },
              child: const Text('刷新'),
            ),
          ],
        ),
        Container(
          key: const ValueKey('admin-ops-summary'),
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(kRadiusCard),
            border: Border.all(color: kCardBorder(cs)),
          ),
          child: snap != null
              ? Text(
                  _opsSummaryText(snap),
                  key: const ValueKey('admin-ops-summary-text'),
                  style: const TextStyle(fontSize: 12.5, height: 1.5),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _opsError == null
                          ? '正在读取服务端诊断…'
                          : '服务端诊断接口不可用（旧版服务端或未连接）：$_opsError',
                      key: const ValueKey('admin-ops-fallback'),
                      style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '本机已知：成员 ${_overview?.membersTotal ?? _members.length} · '
                      '数据库 ${formatAdminBytes(_overview?.dbSizeBytes)} · '
                      '附件 ${formatAdminBytes(_overview?.uploadsSizeBytes)} · '
                      '最近备份 ${_overview?.lastBackup == null ? '暂无' : '${_overview!.lastBackup!.name.isEmpty ? '已记录' : _overview!.lastBackup!.name}（${formatAdminTime(_overview!.lastBackup!.createdAt)}）'}',
                      style: const TextStyle(fontSize: 12.5, height: 1.45),
                    ),
                  ],
                ),
        ),
        const SizedBox(height: 14),
        Text(
          '功能实验范围',
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 6),
        _buildExperimentsSection(cs),
        const SizedBox(height: 6),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Text(
            '停用仅暂停新定时任务与外部调用，保留数据与导出，重开恢复原状态。'
            '实验范围可选：关闭 / 仅自己 / 指定成员 / 全家；未知功能 ID 由服务端返回列表动态展示。',
            key: const ValueKey('experiment-notice'),
            style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant),
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 成员动作
  // ---------------------------------------------------------------------------

  Future<void> _toggleMember(AdminMember m) async {
    if (_busyMembers.contains(m.id)) return;
    setState(() => _busyMembers.add(m.id));
    try {
      final active = await _service.toggleMember(m.id, active: !m.isActive);
      if (!mounted) return;
      setState(() {
        _busyMembers.remove(m.id);
        _members = <AdminMember>[
          for (final x in _members) x.id == m.id ? x.copyWith(isActive: active) : x,
        ];
      });
      _snack(active ? '已恢复「${m.name}」的账号' : '已停用「${m.name}」的账号');
      unawaited(_refreshQuiet());
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyMembers.remove(m.id));
      _snack(_messageOf(e));
    }
  }

  Future<void> _rotateKey(AdminMember m) async {
    if (_busyMembers.contains(m.id)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重置 API Key'),
        content: Text(
          '确定要重置「${m.name}」的 API Key 吗？旧 Key 将立即失效，'
          '该成员需要用新 Key 重新连接 App，历史数据不受影响。',
        ),
        actions: [
          TextButton(
            key: const ValueKey('admin-rotate-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('admin-rotate-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认重置'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busyMembers.add(m.id));
    try {
      final res = await _service.rotateKey(m.id);
      if (!mounted) return;
      setState(() => _busyMembers.remove(m.id));
      await _showKeyDialog(
        title: '已重置 API Key',
        name: m.name,
        apiKey: res.apiKey,
        warning: res.warning ?? '旧 Key 已立即失效，请将新 Key 发给对应成员',
      );
      if (mounted) unawaited(_refreshQuiet());
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyMembers.remove(m.id));
      _snack(_messageOf(e));
    }
  }

  Future<void> _addMember() async {
    if (_creatingMember) return;
    final draft = await showDialog<_NewMemberDraft>(
      context: context,
      builder: (_) => const _AddMemberDialog(),
    );
    if (draft == null || !mounted) return;
    setState(() => _creatingMember = true);
    try {
      final created = await _service.createMember(name: draft.name, role: draft.role);
      if (!mounted) return;
      setState(() => _creatingMember = false);
      unawaited(_refreshQuiet());
      await _showKeyDialog(
        title: '新成员已创建',
        name: created.name,
        apiKey: created.apiKey,
        warning: created.warning ?? '此 Key 仅显示一次，请立即保存并发送给对应成员',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _creatingMember = false);
      _snack(_messageOf(e));
    }
  }

  Future<void> _openQuotaDialog(AdminMember m) async {
    if (_busyMembers.contains(m.id)) return;
    final draft = await showDialog<_QuotaDraft>(
      context: context,
      builder: (_) => _QuotaDialog(member: m),
    );
    if (draft == null || !mounted) return;
    setState(() => _busyMembers.add(m.id));
    try {
      final quota = await _service.setQuota(
        m.id,
        windowTokenLimit: draft.windowTokenLimit,
        clearWindowLimit: draft.windowTokenLimit == null,
        allowByok: draft.allowByok,
      );
      if (!mounted) return;
      setState(() {
        _busyMembers.remove(m.id);
        _members = <AdminMember>[
          for (final x in _members)
            x.id == m.id
                ? x.withQuota(
                    windowTokenLimit: quota.windowTokenLimit,
                    allowByok: quota.allowByok,
                  )
                : x,
        ];
      });
      _snack('已保存「${m.name}」的配额设置');
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyMembers.remove(m.id));
      _snack(_messageOf(e));
    }
  }

  Future<void> _triggerBackup() async {
    if (_triggeringBackup) return;
    setState(() => _triggeringBackup = true);
    try {
      final backup = await _service.triggerBackup();
      if (!mounted) return;
      setState(() {
        _triggeringBackup = false;
        _backups = <AdminBackup>[
          backup,
          ..._backups.where((b) => b.name != backup.name),
        ];
        _overview = _overview?.copyWith(lastBackup: backup);
      });
      _snack('备份完成：${backup.name}');
      unawaited(_refreshQuiet());
    } catch (e) {
      if (!mounted) return;
      setState(() => _triggeringBackup = false);
      _snack(_messageOf(e));
    }
  }

  Future<void> _showKeyDialog({
    required String title,
    required String name,
    required String apiKey,
    required String warning,
  }) {
    return showDialog<void>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          key: const ValueKey('admin-key-dialog'),
          title: Text(title),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$name · 新 API Key',
                  style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: SelectableText(
                    apiKey,
                    key: const ValueKey('admin-key-value'),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.warning_amber_rounded, size: 16, color: kWarning),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        warning,
                        style: TextStyle(fontSize: 12, height: 1.35, color: cs.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              key: const ValueKey('admin-key-close'),
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
            FilledButton.icon(
              key: const ValueKey('admin-key-copy'),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: apiKey));
                if (ctx.mounted) {
                  ScaffoldMessenger.maybeOf(ctx)
                    ?..hideCurrentSnackBar()
                    ..showSnackBar(
                      const SnackBar(
                        content: Text('已复制 API Key'),
                        behavior: SnackBarBehavior.floating,
                        duration: Duration(seconds: 2),
                      ),
                    );
                }
              },
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: const Text('复制 Key'),
            ),
          ],
        );
      },
    );
  }

  void _openLlmAdmin() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => LlmAdminPage(state: widget.state)),
    );
  }

  void _openRecycleBin() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => RecycleBinPage(state: widget.state)),
    );
  }

  // ---------------------------------------------------------------------------
  // v2.0 公告管理（Tab 4）
  // ---------------------------------------------------------------------------

  Future<void> _editAnnouncement([Announcement? existing]) async {
    if (_savingAnnouncement) return;
    final draft = await showDialog<AnnouncementDraft>(
      context: context,
      builder: (_) => _AnnouncementEditorDialog(initial: existing),
    );
    if (draft == null || !mounted) return;
    setState(() => _savingAnnouncement = true);
    try {
      if (existing == null) {
        final created = await _service.createAnnouncement(draft);
        if (!mounted) return;
        setState(() {
          _savingAnnouncement = false;
          _announcements = <Announcement>[
            created,
            ..._announcements.where((a) => a.id != created.id),
          ];
          _announcementsError = null;
        });
        _snack('已发布公告「${created.title}」');
      } else {
        final updated = await _service.updateAnnouncement(existing.id, draft);
        if (!mounted) return;
        setState(() {
          _savingAnnouncement = false;
          _announcements = <Announcement>[
            for (final a in _announcements) a.id == updated.id ? updated : a,
          ];
          _announcementsError = null;
        });
        _snack('已保存公告「${updated.title}」');
      }
      unawaited(_refreshQuiet());
    } catch (e) {
      if (!mounted) return;
      setState(() => _savingAnnouncement = false);
      _snack(_messageOf(e));
    }
  }

  Future<void> _deleteAnnouncement(Announcement a) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除公告'),
        content: Text('确定删除「${a.title}」吗？删除后客户端不再展示这条公告。'),
        actions: [
          TextButton(
            key: const ValueKey('announcement-delete-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('announcement-delete-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await _service.deleteAnnouncement(a.id);
      if (!mounted) return;
      setState(() {
        _announcements = _announcements.where((x) => x.id != a.id).toList(growable: false);
      });
      _snack('已删除公告「${a.title}」');
    } catch (e) {
      if (!mounted) return;
      _snack(_messageOf(e));
    }
  }

  Widget _buildAnnouncementsTab() {
    final cs = Theme.of(context).colorScheme;
    return ListView(
      key: const ValueKey('admin-announcements-tab'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Text(
          '公告会按生效时间推送给对应成员：顶部横幅 / 首次弹窗 / 仅消息中心；支持置顶、可关闭、已读统计与到期收起。',
          style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 10),
        FilledButton.icon(
          key: const ValueKey('admin-announcement-new'),
          onPressed: _savingAnnouncement ? null : () => _editAnnouncement(),
          icon: const Icon(Icons.campaign_outlined, size: 18),
          label: Text(_savingAnnouncement ? '保存中…' : '新建公告'),
        ),
        const SizedBox(height: 10),
        if (_announcementsError != null)
          Padding(
            key: const ValueKey('admin-announcements-error'),
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '公告加载失败：$_announcementsError',
              style: TextStyle(fontSize: 12.5, color: cs.error),
            ),
          ),
        if (_announcements.isEmpty)
          Padding(
            key: const ValueKey('admin-announcements-empty'),
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text(
                '暂无公告，点「新建公告」发布第一条',
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ),
          )
        else
          for (final a in _announcements) ...[
            _buildAnnouncementTile(a),
            const SizedBox(height: 10),
          ],
      ],
    );
  }

  Widget _buildAnnouncementTile(Announcement a) {
    final cs = Theme.of(context).colorScheme;
    final style = announcementStyle(context, a.kind);
    final body = a.body.trim();
    final now = DateTime.now();
    final windowStatus = announcementWindowStatusLabel(a, now);
    return Container(
      key: ValueKey('admin-announcement-${a.id}'),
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
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: style.background,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(style.icon, size: 17, color: style.foreground),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  a.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, height: 1.25),
                ),
              ),
              if (a.pinned)
                Container(
                  margin: const EdgeInsets.only(left: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: cs.secondaryContainer,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '置顶',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: cs.onSecondaryContainer,
                    ),
                  ),
                ),
            ],
          ),
          if (body.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              body,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, height: 1.35, color: cs.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 6),
          Text(
            [
              '类型：${a.kindLabel}',
              '展示：${a.displayModeLabel}',
              '范围：${a.targetScopeLabel}',
              '已读：${a.readCount}',
              '状态：$windowStatus',
            ].join(' · '),
            key: ValueKey('admin-announcement-status-${a.id}'),
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          Text(
            [
              '已读统计：${a.readCount} 人已读',
              if (a.targetScope == 'role' && a.targetRoles.isNotEmpty)
                '目标角色：${a.targetRoles.join('、')}',
              if (a.targetScope == 'members' && a.targetMemberIds.isNotEmpty)
                '目标成员：${a.targetMemberIds.length} 人',
            ].join(' · '),
            key: ValueKey('admin-announcement-reads-${a.id}'),
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          Text(
            [
              '时间：${announcementWindowText(a)}',
              if (!a.dismissible) '不可关闭',
            ].join(' · '),
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton.icon(
                key: ValueKey('admin-announcement-edit-${a.id}'),
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: _savingAnnouncement ? null : () => _editAnnouncement(a),
                icon: const Icon(Icons.edit_outlined, size: 16),
                label: const Text('编辑'),
              ),
              const SizedBox(width: 4),
              TextButton.icon(
                key: ValueKey('admin-announcement-delete-${a.id}'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: cs.error,
                ),
                onPressed: () => _deleteAnnouncement(a),
                icon: const Icon(Icons.delete_outline_rounded, size: 16),
                label: const Text('删除'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 构建
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    if (!_isAdmin) {
      return Scaffold(
        appBar: AppBar(title: const Text('管理员控制台')),
        body: Center(
          key: const ValueKey('admin_forbidden'),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.lock_outline_rounded,
                  size: 44,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                const SizedBox(height: 12),
                Text(
                  '仅管理员可访问',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                ),
                const SizedBox(height: 6),
                Text(
                  '当前账号没有管理控制台权限，请联系家庭管理员。',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('管理员控制台'),
        actions: [
          IconButton(
            key: const ValueKey('admin-refresh'),
            tooltip: '刷新',
            onPressed: _loading ? null : _loadAll,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
        bottom: TabBar(
          controller: _tab,
          isScrollable: MediaQuery.textScalerOf(context).scale(12)>15,
          labelStyle:const TextStyle(fontSize:12,fontWeight:FontWeight.w600),
          labelPadding: const EdgeInsets.symmetric(horizontal: 3),
          tabs: const [
            Tab(key: ValueKey('admin-tab-members'), child:Tooltip(message:'成员与密钥',child:Text('成员'))),
            Tab(key: ValueKey('admin-tab-ai'), child:Tooltip(message:'AI 与配额',child:Text('AI 配额'))),
            Tab(key: ValueKey('admin-tab-backup'), child:Tooltip(message:'备份与健康',child:Text('备份'))),
            Tab(key: ValueKey('admin-tab-announcements'), child:Tooltip(message:'公告',child:Text('公告'))),
            Tab(key: ValueKey('admin-tab-governance'), child:Tooltip(message:'提权与运维',child:Text('运维'))),
          ],
        ),
      ),
      body: SafeArea(
        top: false,
        child: _buildBody(),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(
        child: CircularProgressIndicator(key: ValueKey('admin-loading')),
      );
    }
    if (_error != null) {
      final cs = Theme.of(context).colorScheme;
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            key: const ValueKey('admin-error'),
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_rounded, size: 40, color: cs.onSurfaceVariant),
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: cs.onSurface),
              ),
              const SizedBox(height: 14),
              OutlinedButton.icon(
                key: const ValueKey('admin-retry'),
                onPressed: _loadAll,
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    switch (_tab.index) {
      case 1:
        return _buildAiTab();
      case 2:
        return _buildBackupTab();
      case 3:
        return _buildAnnouncementsTab();
      case 4:
        return _buildGovernanceTab();
      case 0:
      default:
        return _buildMembersTab();
    }
  }

  // ---------------------------------------------------------------------------
  // Tab 1：成员与密钥
  // ---------------------------------------------------------------------------

  Widget _buildMembersTab() {
    final o = _overview;
    return ListView(
      key: const ValueKey('admin-members-tab'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _SummaryChip(
              key: const ValueKey('admin-summary-members'),
              icon: Icons.group_outlined,
              label: '成员 ${o?.membersTotal ?? _members.length}',
            ),
            _SummaryChip(
              key: const ValueKey('admin-summary-online'),
              icon: Icons.wifi_tethering_rounded,
              label: '在线 ${o?.membersOnline ?? _members.where((m) => m.isOnline && m.isActive).length}',
            ),
            _SummaryChip(
              key: const ValueKey('admin-summary-active'),
              icon: Icons.verified_user_outlined,
              label: '启用 ${o?.membersActive ?? _members.where((m) => m.isActive).length}',
            ),
          ],
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const ValueKey('admin-add-member'),
          onPressed: _creatingMember ? null : _addMember,
          icon: _creatingMember
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.person_add_alt_1_outlined, size: 18),
          label: const Text('新增成员'),
        ),
        const SizedBox(height: 6),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          child: Text(
            '为家人创建账号后会生成一次性 API Key（仅显示一次，可复制后发给对方）。',
            style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ),
        const SizedBox(height: 8),
        if (_members.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text(
                '暂无成员列表',
                key: const ValueKey('admin-members-empty'),
                style: TextStyle(fontSize: 13, color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ),
          )
        else
          for (final m in _members) ...[
            _buildMemberTile(m),
            const SizedBox(height: 10),
          ],
      ],
    );
  }

  Widget _buildMemberTile(AdminMember m) {
    final cs = Theme.of(context).colorScheme;
    final busy = _busyMembers.contains(m.id);

    final String presence;
    final Color dotColor;
    if (!m.isActive) {
      presence = '已停用';
      dotColor = cs.outlineVariant;
    } else if (m.isOnline) {
      presence = '在线';
      dotColor = kSuccess;
    } else if (m.lastSeenAt != null) {
      presence = '最近活跃 ${formatAdminTime(m.lastSeenAt)}';
      dotColor = cs.outlineVariant;
    } else {
      presence = '暂无活跃记录';
      dotColor = cs.outlineVariant;
    }

    return Container(
      key: ValueKey('admin-member-${m.id}'),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: kCardBorder(cs)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  m.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: m.isAdmin ? cs.primaryContainer : cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  m.isAdmin ? '管理员' : '成员',
                  key: ValueKey('admin-member-role-${m.id}'),
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: m.isAdmin ? cs.onPrimaryContainer : cs.onSurfaceVariant,
                  ),
                ),
              ),
              if (!m.isActive) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: kWarning.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: const Text(
                    '已停用',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: kWarning,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 5),
          Text(
            presence,
            key: ValueKey('admin-member-presence-${m.id}'),
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          if (m.hasQuotaInfo) ...[
            const SizedBox(height: 3),
            Text(
              _quotaSummary(m),
              key: ValueKey('admin-member-quota-${m.id}'),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              OutlinedButton(
                key: ValueKey('admin-toggle-${m.id}'),
                onPressed: busy ? null : () => _toggleMember(m),
                style: _compactButtonStyle,
                child: Text(m.isActive ? '停用' : '恢复'),
              ),
              OutlinedButton(
                key: ValueKey('admin-rotate-${m.id}'),
                onPressed: busy ? null : () => _rotateKey(m),
                style: _compactButtonStyle,
                child: const Text('重置 Key'),
              ),
              OutlinedButton(
                key: ValueKey('admin-quota-${m.id}'),
                onPressed: busy ? null : () => _openQuotaDialog(m),
                style: _compactButtonStyle,
                child: const Text('配额设置'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static final ButtonStyle _compactButtonStyle = OutlinedButton.styleFrom(
    visualDensity: VisualDensity.compact,
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
    minimumSize: const Size(0, 34),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  String _quotaSummary(AdminMember m) {
    if (!m.hasQuotaInfo) return '配额：未设置（默认不限）';
    final limit = m.windowTokenLimit;
    final limitText = limit == null ? '不限' : formatAdminCount(limit);
    final byokText = (m.allowByok ?? true) ? '允许 BYOK' : '禁止 BYOK';
    return '窗口 Token 限额：$limitText · $byokText';
  }

  // ---------------------------------------------------------------------------
  // Tab 2：AI 模型与配额
  // ---------------------------------------------------------------------------

  Widget _buildAiTab() {
    final cs = Theme.of(context).colorScheme;
    final tokens = _overview?.aiTokens7d ?? 0;
    return ListView(
      key: const ValueKey('admin-ai-tab'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          color: cs.primaryContainer.withValues(alpha: 0.45),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(kRadiusCard),
            side: BorderSide(color: cs.primary.withValues(alpha: 0.25)),
          ),
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            key: const ValueKey('admin-open-llm-admin'),
            leading: Icon(Icons.route_outlined, color: cs.primary),
            title: const Text(
              '打开 AI 模型与路由管理',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            subtitle: const Text('服务端模型路由、共享 Key 与连通性探测'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: _openLlmAdmin,
          ),
        ),
        const SizedBox(height: 14),
        Text(
          '全员消耗（近 7 天）',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(kRadiusCard),
            border: Border.all(color: kCardBorder(cs)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '近 7 天全员 AI Token 消耗',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              Text(
                formatAdminCount(tokens),
                key: const ValueKey('admin-ai-tokens-7d'),
                style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  fontFeatures: kTabularFigures,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '仅统计 Token 用量，不含对话正文。',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Text(
          '按成员配额',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 6),
        Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          color: cs.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(kRadiusCard),
            side: BorderSide(color: kCardBorder(cs)),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              if (_members.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('暂无成员', style: TextStyle(fontSize: 13)),
                ),
              for (var i = 0; i < _members.length; i++) ...[
                if (i > 0)
                  Divider(height: 1, indent: 16, endIndent: 16, color: kCardBorder(cs)),
                ListTile(
                  key: ValueKey('admin-quota-quick-${_members[i].id}'),
                  dense: true,
                  title: Text(
                    _members[i].name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    _members[i].hasQuotaInfo
                        ? _quotaSummary(_members[i])
                        : '窗口限额：不限 · 允许 BYOK（默认）',
                    maxLines: 2,
                    style: const TextStyle(fontSize: 12),
                  ),
                  trailing: const Text(
                    '配额设置',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                  ),
                  onTap: () => _openQuotaDialog(_members[i]),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 10),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Text(
            '配额仅限制该成员可用的 AI Token 用量与是否允许自带 BYOK Key；'
            '管理员无法查看任何成员的私人对话正文与私人账本明细。',
            style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant),
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 3：数据备份与系统健康
  // ---------------------------------------------------------------------------

  Widget _buildBackupTab() {
    final cs = Theme.of(context).colorScheme;
    final o = _overview;
    final last = o?.lastBackup;
    final lastVerified = last?.verified;

    return ListView(
      key: const ValueKey('admin-backup-tab'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(kRadiusCard),
            border: Border.all(color: kCardBorder(cs)),
          ),
          child: Column(
            children: [
              ListTile(
                key: const ValueKey('admin-stat-db'),
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.storage_rounded, color: cs.primary),
                title: const Text('SQLite 体积'),
                trailing: Text(
                  formatAdminBytes(o?.dbSizeBytes),
                  key: const ValueKey('admin-stat-db-value'),
                  style: const TextStyle(fontWeight: FontWeight.w700, fontFeatures: kTabularFigures),
                ),
              ),
              Divider(height: 1, color: kCardBorder(cs)),
              ListTile(
                key: const ValueKey('admin-stat-uploads'),
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.photo_library_outlined, color: cs.primary),
                title: const Text('附件占用'),
                trailing: Text(
                  formatAdminBytes(o?.uploadsSizeBytes),
                  key: const ValueKey('admin-stat-uploads-value'),
                  style: const TextStyle(fontWeight: FontWeight.w700, fontFeatures: kTabularFigures),
                ),
              ),
              Divider(height: 1, color: kCardBorder(cs)),
              ListTile(
                key: const ValueKey('admin-stat-tokens'),
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.auto_graph_rounded, color: cs.primary),
                title: const Text('近 7 天 Token'),
                trailing: Text(
                  formatAdminCount(o?.aiTokens7d),
                  key: const ValueKey('admin-stat-tokens-value'),
                  style: const TextStyle(fontWeight: FontWeight.w700, fontFeatures: kTabularFigures),
                ),
              ),
              Divider(height: 1, color: kCardBorder(cs)),
              ListTile(
                key: const ValueKey('admin-stat-backup'),
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.verified_outlined, color: cs.primary),
                title: const Text('最近备份'),
                subtitle: Text(
                  last == null || last.createdAt.isEmpty
                      ? '暂无备份记录'
                      : '${formatAdminTime(last.createdAt)} · ${formatAdminBytes(last.sizeBytes)} · '
                          '${lastVerified == true ? '校验通过' : (lastVerified == false ? '校验未通过' : '未校验')}',
                  key: const ValueKey('admin-stat-backup-subtitle'),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        FilledButton.icon(
          key: const ValueKey('admin-backup-trigger'),
          onPressed: _triggeringBackup ? null : _triggerBackup,
          icon: _triggeringBackup
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.backup_outlined, size: 18),
          label: Text(_triggeringBackup ? '正在备份…' : '一键触发备份'),
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Text(
            '将立即生成一份服务端 SQLite 快照并校验；不会中断正在使用 App 的家人。',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ),
        const SizedBox(height: 8),
        ListTile(
          key: const ValueKey('admin-open-recycle'),
          contentPadding: const EdgeInsets.symmetric(horizontal: 4),
          leading: Icon(Icons.delete_outline_rounded, color: cs.primary),
          title: const Text('查看回收站'),
          subtitle: const Text('查看并恢复已删除的内容'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: _openRecycleBin,
        ),
        const SizedBox(height: 8),
        Text(
          '最近备份记录',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 6),
        if (_backupsError != null)
          Container(
            key: const ValueKey('admin-backups-error'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(kRadiusCard),
              border: Border.all(color: kCardBorder(cs)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '备份记录加载失败：$_backupsError',
                    style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                  ),
                ),
                TextButton(
                  key: const ValueKey('admin-backups-retry'),
                  onPressed: _loadAll,
                  child: const Text('重试'),
                ),
              ],
            ),
          )
        else if (_backups.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              '暂无备份记录',
              key: const ValueKey('admin-backup-empty'),
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
          )
        else
          Column(
            key: const ValueKey('admin-backup-list'),
            children: [
              for (final b in _backups) ...[
                _buildBackupTile(b),
                const SizedBox(height: 8),
              ],
            ],
          ),
      ],
    );
  }

  Widget _buildBackupTile(AdminBackup b) {
    final cs = Theme.of(context).colorScheme;
    final verified = b.verified;
    final String badgeText;
    final Color badgeColor;
    if (verified == true) {
      badgeText = '已校验';
      badgeColor = kSuccess;
    } else if (verified == false) {
      badgeText = '校验未通过';
      badgeColor = kWarning;
    } else {
      badgeText = '未校验';
      badgeColor = cs.onSurfaceVariant;
    }
    return Container(
      key: ValueKey('admin-backup-item-${b.name}'),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: kCardBorder(cs)),
      ),
      child: Row(
        children: [
          Icon(Icons.archive_outlined, size: 20, color: cs.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  b.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  '${formatAdminTime(b.createdAt)} · ${formatAdminBytes(b.sizeBytes)}',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: badgeColor.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              badgeText,
              key: ValueKey('admin-backup-verified-${b.name}'),
              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: badgeColor),
            ),
          ),
        ],
      ),
    );
  }
}

/// 总览摘要小胶囊。
class _SummaryChip extends StatelessWidget {
  const _SummaryChip({super.key, required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: kCardBorder(cs)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: cs.primary),
          const SizedBox(width: 5),
          Text(
            label,
            style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

/// 新增成员对话框：名称 + 角色（成员 / 管理员）。
class _AddMemberDialog extends StatefulWidget {
  const _AddMemberDialog();

  @override
  State<_AddMemberDialog> createState() => _AddMemberDialogState();
}

class _AddMemberDialogState extends State<_AddMemberDialog> {
  final TextEditingController _name = TextEditingController();
  String _role = 'member';
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '请填写成员称呼');
      return;
    }
    Navigator.of(context).pop<_NewMemberDraft>((name: name, role: _role));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('新增家庭成员'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('admin-add-member-name'),
              controller: _name,
              autofocus: true,
              maxLength: 32,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                labelText: '成员称呼（如 妈妈 / 伴侣）',
                errorText: _error,
                counterText: '',
              ),
            ),
            const SizedBox(height: 12),
            Text('角色', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            const SizedBox(height: 6),
            Row(
              children: [
                ChoiceChip(
                  key: const ValueKey('admin-add-member-role-member'),
                  label: const Text('成员'),
                  selected: _role == 'member',
                  onSelected: (_) => setState(() => _role = 'member'),
                ),
                const SizedBox(width: 8),
                ChoiceChip(
                  key: const ValueKey('admin-add-member-role-admin'),
                  label: const Text('管理员'),
                  selected: _role == 'admin',
                  onSelected: (_) => setState(() => _role = 'admin'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '管理员可管理成员、AI 路由与数据备份；成员仅能使用自己的功能与数据。',
              style: TextStyle(fontSize: 11.5, height: 1.35, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('admin-add-member-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('admin-add-member-submit'),
          onPressed: _submit,
          child: const Text('创建'),
        ),
      ],
    );
  }
}

/// 配额设置对话框：窗口 Token 限额（空 = 不限）+ 允许自带 BYOK Key 开关。
///
/// 服务端没有按成员读取配额的专用 GET，因此默认展示「留空 = 不限、允许 BYOK」；
/// 若本次会话内刚保存过（成员对象已知配额），则回显上次保存的值。
class _QuotaDialog extends StatefulWidget {
  const _QuotaDialog({required this.member});

  final AdminMember member;

  @override
  State<_QuotaDialog> createState() => _QuotaDialogState();
}

class _QuotaDialogState extends State<_QuotaDialog> {
  late final TextEditingController _limit;
  late bool _allowByok;
  String? _error;

  @override
  void initState() {
    super.initState();
    final current = widget.member.windowTokenLimit;
    _limit = TextEditingController(text: current == null ? '' : current.round().toString());
    _allowByok = widget.member.allowByok ?? true;
  }

  @override
  void dispose() {
    _limit.dispose();
    super.dispose();
  }

  void _submit() {
    final raw = _limit.text.trim().replaceAll(',', '').replaceAll('，', '');
    int? limit;
    if (raw.isNotEmpty) {
      final parsed = int.tryParse(raw);
      if (parsed == null || parsed <= 0) {
        setState(() => _error = '请输入正整数，留空表示不限');
        return;
      }
      limit = parsed;
    }
    Navigator.of(context).pop<_QuotaDraft>(
      (windowTokenLimit: limit, allowByok: _allowByok),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text('配额设置 · ${widget.member.name}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('admin-quota-limit-field'),
              controller: _limit,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9,，]'))],
              decoration: InputDecoration(
                labelText: '窗口 Token 限额（留空 = 不限）',
                errorText: _error,
              ),
            ),
            const SizedBox(height: 6),
            SwitchListTile.adaptive(
              key: const ValueKey('admin-quota-byok-switch'),
              contentPadding: EdgeInsets.zero,
              title: const Text('允许自带 BYOK Key', style: TextStyle(fontSize: 14)),
              subtitle: Text(
                '关闭后该成员只能使用服务端共享模型 Key',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
              value: _allowByok,
              onChanged: (v) => setState(() => _allowByok = v),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('admin-quota-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('admin-quota-save'),
          onPressed: _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// v2.0 公告编辑对话框（含复用横幅组件的实时预览）
// ---------------------------------------------------------------------------

/// v2.2 P1：公告模板预设（标题 / 正文 / 类型 / 展示形式 / 目标 / 默认时间窗），
/// 使用后仍可继续编辑标题、正文与时间窗。
class AnnouncementTemplatePreset {
  const AnnouncementTemplatePreset({
    required this.id,
    required this.label,
    required this.title,
    required this.body,
    required this.kind,
    required this.displayMode,
    required this.targetScope,
    required this.dismissible,
    required this.pinned,
    this.window,
  });

  final String id;
  final String label;
  final String title;
  final String body;
  final String kind;
  final String displayMode;
  final String targetScope;
  final bool dismissible;
  final bool pinned;
  final Duration? window;
}

const List<AnnouncementTemplatePreset> kAnnouncementTemplates = <AnnouncementTemplatePreset>[
  AnnouncementTemplatePreset(
    id: 'maintenance',
    label: '维护通知',
    title: '系统维护通知',
    body: '今晚将进行系统维护升级，期间部分功能可能短暂不可用，请提前保存内容。',
    kind: 'maintenance',
    displayMode: 'banner',
    targetScope: 'all',
    dismissible: true,
    pinned: true,
    window: Duration(hours: 4),
  ),
  AnnouncementTemplatePreset(
    id: 'important',
    label: '重要提醒',
    title: '重要提醒',
    body: '请留意以下重要事项，及时处理。',
    kind: 'important',
    displayMode: 'popup',
    targetScope: 'all',
    dismissible: true,
    pinned: false,
    window: Duration(hours: 24),
  ),
  AnnouncementTemplatePreset(
    id: 'event',
    label: '活动通知',
    title: '活动通知',
    body: '近期活动安排如下，欢迎参加。',
    kind: 'info',
    displayMode: 'banner',
    targetScope: 'all',
    dismissible: true,
    pinned: false,
    window: Duration(days: 7),
  ),
  // v2.3 §10.1：补维护 / 停机 / 上线 / 迁移模板（维护为既有 maintenance，新增停机、上线、迁移）。
  AnnouncementTemplatePreset(
    id: 'downtime',
    label: '停机通知',
    title: '服务停机通知',
    body: '服务将于以下时间停机，期间无法登录或同步，请提前保存内容并安排使用时间。',
    kind: 'maintenance',
    displayMode: 'popup',
    targetScope: 'all',
    dismissible: false,
    pinned: true,
    window: Duration(hours: 6),
  ),
  AnnouncementTemplatePreset(
    id: 'release',
    label: '上线通知',
    title: '新版本上线',
    body: '新版本已上线，包含体验改进与修复；更新后如遇问题可在设置中反馈。',
    kind: 'info',
    displayMode: 'banner',
    targetScope: 'all',
    dismissible: true,
    pinned: false,
    window: Duration(days: 3),
  ),
  AnnouncementTemplatePreset(
    id: 'migration',
    label: '迁移通知',
    title: '数据迁移通知',
    body: '服务将进行数据迁移，迁移期间部分同步可能延迟；迁移完成后会再次通知，无需重复操作。',
    kind: 'maintenance',
    displayMode: 'banner',
    targetScope: 'all',
    dismissible: true,
    pinned: true,
    window: Duration(hours: 12),
  ),
  AnnouncementTemplatePreset(
    id: 'blank',
    label: '空白',
    title: '',
    body: '',
    kind: 'info',
    displayMode: 'banner',
    targetScope: 'all',
    dismissible: true,
    pinned: false,
  ),
];

AnnouncementTemplatePreset? announcementTemplateById(String id) {
  for (final tpl in kAnnouncementTemplates) {
    if (tpl.id == id) return tpl;
  }
  return null;
}

List<String> _splitTargetList(String raw) {
  final out = <String>[];
  for (final part in raw.split(RegExp(r'[,，\s]+'))) {
    final t = part.trim();
    if (t.isNotEmpty && !out.contains(t)) out.add(t);
  }
  return out;
}

class _AnnouncementEditorDialog extends StatefulWidget {
  const _AnnouncementEditorDialog({this.initial});

  final Announcement? initial;

  @override
  State<_AnnouncementEditorDialog> createState() => _AnnouncementEditorDialogState();
}

class _AnnouncementEditorDialogState extends State<_AnnouncementEditorDialog> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _bodyCtrl;
  late final TextEditingController _startsCtrl;
  late final TextEditingController _endsCtrl;
  late final TextEditingController _rolesCtrl;
  late final TextEditingController _membersCtrl;

  late String _kind;
  late String _displayMode;
  late String _targetScope;
  late bool _dismissible;
  late bool _pinned;
  String? _error;

  @override
  void initState() {
    super.initState();
    final a = widget.initial;
    _titleCtrl = TextEditingController(text: a?.title ?? '');
    _bodyCtrl = TextEditingController(text: a?.body ?? '');
    _startsCtrl = TextEditingController(text: a?.startsAt ?? '');
    _endsCtrl = TextEditingController(text: a?.endsAt ?? '');
    _rolesCtrl = TextEditingController(text: (a?.targetRoles ?? const <String>[]).join(', '));
    _membersCtrl = TextEditingController(text: (a?.targetMemberIds ?? const <String>[]).join(', '));
    _kind = a?.kind ?? 'info';
    _displayMode = a?.displayMode ?? 'banner';
    _targetScope = a?.targetScope ?? 'all';
    _dismissible = a?.dismissible ?? true;
    _pinned = a?.pinned ?? false;
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _bodyCtrl.dispose();
    _startsCtrl.dispose();
    _endsCtrl.dispose();
    _rolesCtrl.dispose();
    _membersCtrl.dispose();
    super.dispose();
  }

  AnnouncementDraft _draft() {
    final title = _titleCtrl.text.trim();
    final starts = _startsCtrl.text.trim();
    final ends = _endsCtrl.text.trim();
    return AnnouncementDraft(
      title: title.isEmpty ? '公告标题预览' : title,
      body: _bodyCtrl.text,
      kind: _kind,
      startsAt: starts.isEmpty ? null : starts,
      endsAt: ends.isEmpty ? null : ends,
      targetScope: _targetScope,
      targetRoles: _splitTargetList(_rolesCtrl.text),
      targetMemberIds: _splitTargetList(_membersCtrl.text),
      displayMode: _displayMode,
      dismissible: _dismissible,
      pinned: _pinned,
    );
  }

  Announcement _previewAnnouncement(AnnouncementDraft d) {
    return Announcement(
      id: 'preview',
      title: d.title,
      body: d.body,
      kind: d.kind,
      startsAt: d.startsAt,
      endsAt: d.endsAt,
      targetScope: d.targetScope,
      targetRoles: d.targetRoles,
      targetMemberIds: d.targetMemberIds,
      displayMode: d.displayMode,
      dismissible: d.dismissible,
      pinned: d.pinned,
    );
  }

  /// v2.2 P1：应用公告模板。已有用户输入（标题/正文）且与模板不同时先确认，避免意外覆盖。
  Future<void> _applyTemplate(AnnouncementTemplatePreset tpl) async {
    final currentTitle = _titleCtrl.text.trim();
    final currentBody = _bodyCtrl.text.trim();
    final hasCustomContent = (currentTitle.isNotEmpty && currentTitle != tpl.title) ||
        (currentBody.isNotEmpty && currentBody != tpl.body);
    if (hasCustomContent) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const ValueKey('announcement-template-confirm-dialog'),
          title: Text('使用「${tpl.label}」模板？'),
          content: const Text('将替换当前标题、正文、类型与展示设置（时间窗按模板重新填充），替换后仍可继续修改。'),
          actions: [
            TextButton(
              key: const ValueKey('announcement-template-confirm-cancel'),
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('announcement-template-confirm-apply'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('使用模板'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    final now = DateTime.now().toUtc();
    setState(() {
      _titleCtrl.text = tpl.title;
      _bodyCtrl.text = tpl.body;
      _kind = tpl.kind;
      _displayMode = tpl.displayMode;
      _targetScope = tpl.targetScope;
      _dismissible = tpl.dismissible;
      _pinned = tpl.pinned;
      _rolesCtrl.clear();
      _membersCtrl.clear();
      if (tpl.window == null) {
        _startsCtrl.text = '';
        _endsCtrl.text = '';
      } else {
        _startsCtrl.text = now.toIso8601String();
        _endsCtrl.text = now.add(tpl.window!).toIso8601String();
      }
      _error = null;
    });
  }

  void _submit() {
    final title = _titleCtrl.text.trim();
    if (title.isEmpty) {
      setState(() => _error = '请填写公告标题');
      return;
    }
    final starts = _startsCtrl.text.trim();
    final ends = _endsCtrl.text.trim();
    DateTime? s;
    DateTime? e;
    if (starts.isNotEmpty) {
      s = DateTime.tryParse(starts);
      if (s == null) {
        setState(() => _error = '开始时间格式无效，请填写 ISO 时间（如 2026-12-21T10:00:00Z）或留空');
        return;
      }
    }
    if (ends.isNotEmpty) {
      e = DateTime.tryParse(ends);
      if (e == null) {
        setState(() => _error = '结束时间格式无效，请填写 ISO 时间（如 2026-12-22T10:00:00Z）或留空');
        return;
      }
    }
    if (s != null && e != null && !e.isAfter(s)) {
      setState(() => _error = '结束时间必须晚于开始时间');
      return;
    }
    if (_targetScope == 'role' && _splitTargetList(_rolesCtrl.text).isEmpty) {
      setState(() => _error = '请填写目标角色（如 admin, member）');
      return;
    }
    if (_targetScope == 'members' && _splitTargetList(_membersCtrl.text).isEmpty) {
      setState(() => _error = '请填写目标成员 ID');
      return;
    }
    Navigator.of(context).pop(_draft());
  }

  Widget _chips({
    required List<(String, String)> options,
    required String selected,
    required ValueChanged<String> onSelected,
    required String keyPrefix,
  }) {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final (value, label) in options)
          ChoiceChip(
            key: ValueKey('$keyPrefix-$value'),
            label: Text(label),
            selected: selected == value,
            visualDensity: VisualDensity.compact,
            onSelected: (_) {
              setState(() {
                onSelected(value);
                _error = null;
              });
            },
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final draft = _draft();
    final preview = _previewAnnouncement(draft);
    return AlertDialog(
      key: const ValueKey('announcement-editor-dialog'),
      title: Text(widget.initial == null ? '新建公告' : '编辑公告'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '实时预览',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              Container(
                key: const ValueKey('announcement-preview'),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
                ),
                clipBehavior: Clip.antiAlias,
                child: _displayMode == 'message'
                    ? Padding(
                        padding: const EdgeInsets.all(10),
                        child: Text(
                          '仅消息中心展示：不在首页顶部横幅出现。',
                          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                        ),
                      )
                    : AnnouncementBanner(announcement: preview, preview: true),
              ),
              const SizedBox(height: 10),
              Text(
                '模板（填充常用字段，仍可继续编辑）',
                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 4),
              Wrap(
                key: const ValueKey('announcement-templates'),
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final tpl in kAnnouncementTemplates)
                    ActionChip(
                      key: ValueKey('announcement-template-${tpl.id}'),
                      label: Text(tpl.label),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _applyTemplate(tpl),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('announcement-title'),
                controller: _titleCtrl,
                onChanged: (_) => setState(() => _error = null),
                decoration: const InputDecoration(
                  labelText: '标题（必填）',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('announcement-body'),
                controller: _bodyCtrl,
                onChanged: (_) => setState(() {}),
                maxLines: 3,
                minLines: 2,
                decoration: const InputDecoration(
                  labelText: '正文',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              Text('类型', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
              const SizedBox(height: 4),
              _chips(
                options: const [('info', '信息'), ('maintenance', '维护'), ('important', '重要')],
                selected: _kind,
                keyPrefix: 'announcement-kind',
                onSelected: (v) => _kind = v,
              ),
              const SizedBox(height: 10),
              Text('展示形式', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
              const SizedBox(height: 4),
              _chips(
                options: const [('banner', '顶部横幅'), ('popup', '弹窗（首次）'), ('message', '仅消息中心')],
                selected: _displayMode,
                keyPrefix: 'announcement-display',
                onSelected: (v) => _displayMode = v,
              ),
              const SizedBox(height: 10),
              Text('目标范围', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
              const SizedBox(height: 4),
              _chips(
                options: const [('all', '全体成员'), ('role', '指定角色'), ('members', '指定成员')],
                selected: _targetScope,
                keyPrefix: 'announcement-scope',
                onSelected: (v) => _targetScope = v,
              ),
              if (_targetScope == 'role') ...[
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('announcement-roles'),
                  controller: _rolesCtrl,
                  decoration: const InputDecoration(
                    labelText: '目标角色（逗号分隔，如 admin, member）',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
              if (_targetScope == 'members') ...[
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('announcement-members'),
                  controller: _membersCtrl,
                  decoration: const InputDecoration(
                    labelText: '目标成员 ID（逗号分隔）',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('announcement-starts-at'),
                controller: _startsCtrl,
                decoration: const InputDecoration(
                  labelText: '开始时间（ISO，可留空）',
                  hintText: '2026-12-21T10:00:00Z',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const ValueKey('announcement-ends-at'),
                controller: _endsCtrl,
                decoration: const InputDecoration(
                  labelText: '结束时间（ISO，可留空）',
                  hintText: '2026-12-22T10:00:00Z',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 4),
              SwitchListTile.adaptive(
                key: const ValueKey('announcement-dismissible'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('可关闭', style: TextStyle(fontSize: 13.5)),
                value: _dismissible,
                onChanged: (v) => setState(() => _dismissible = v),
              ),
              SwitchListTile.adaptive(
                key: const ValueKey('announcement-pinned'),
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('置顶', style: TextStyle(fontSize: 13.5)),
                value: _pinned,
                onChanged: (v) => setState(() => _pinned = v),
              ),
              if (_error != null) ...[
                const SizedBox(height: 4),
                Text(
                  _error!,
                  key: const ValueKey('announcement-error'),
                  style: TextStyle(fontSize: 12.5, color: cs.error),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('announcement-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('announcement-save'),
          onPressed: _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
