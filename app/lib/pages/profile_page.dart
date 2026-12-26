// v1.8 §2.5E-2：「我的（ProfilePage）」彻底瘦身。
//
// 一级页只保留 3 个区块（单屏可看完、零压迫感）：
//  1. 个人名片卡：头像 / 昵称 / 家庭角色 / 在线·同步状态 → 账号与家庭成员管理；
//  2. 核心个人设置（4 行）：外观与首页、家庭共享与隐私、AI 助手与记忆、提醒与自动记账；
//  3. 系统与数据（3 行）：数据备份与导出、服务器连接与切换、版本与同步诊断。
//
// 每行仅「图标 + 标题 + 一句话当前摘要 + 右箭头」；原 ProfilePage 的内联表单、成员管理长表单
// 与全部业务工具入口（周报 / 健康 / 趋势 / 厨房 / 人设…）均已移出：设置类进入本目录下的二级页，
// 业务工具由全局侧栏与首页「全部功能」承载。
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'message_center_page.dart';

import '../services/app_state.dart';
import '../services/kitchen_feature_flag.dart';
import '../theme/tokens.dart';
import '../utils/app_version.dart';
import '../utils/feature_catalog.dart';
import '../utils/feature_directory.dart';
import '../utils/personal_tool_tip.dart';
import '../widgets/home/home_sheets.dart';
import '../widgets/member_avatar.dart';
import 'admin_console_page.dart';
import 'family_plan_hub_page.dart';
import 'home_preferences_page.dart' show AppStateRegistry;
import 'settings/ai_assistant_settings_page.dart';
import 'settings/appearance_home_settings_page.dart';
import 'settings/backup_export_page.dart';
import 'settings/connection_and_account_page.dart';
import 'settings/family_feedback_inbox_page.dart';
import 'settings/health_center_page.dart';
import 'settings/privacy_sharing_settings_page.dart';
import 'settings/reminder_autorecord_settings_page.dart';
import 'settings/settings_search_page.dart';
import 'settings/settings_ui.dart';
import 'settings/version_sync_diagnostics_page.dart';

class ProfilePage extends StatefulWidget {
  final AppState state;

  /// 厨房显示开关；缺省使用进程内共享的 [KitchenFeatureFlag.instance]（测试可注入）。
  final KitchenFeatureFlag? kitchenFlag;

  /// 管理员 LLM 路由面板的打开回调（第二波 ai-app 接线；缺省时占位入口给出提示）。
  final VoidCallback? onOpenLlmAdmin;

  /// v1.8.1 §2.4：管理员控制台的打开回调；缺省时直接 push [AdminConsolePage]。
  final VoidCallback? onOpenAdminConsole;

  const ProfilePage({
    super.key,
    required this.state,
    this.kitchenFlag,
    this.onOpenLlmAdmin,
    this.onOpenAdminConsole,
  });

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  late KitchenFeatureFlag _kitchenFlag;

  AppState get _s => widget.state;

  @override
  void initState() {
    super.initState();
    _kitchenFlag = widget.kitchenFlag ?? KitchenFeatureFlag.instance;
    _kitchenFlag.addListener(_onChanged);
    _kitchenFlag.ensureLoaded();
    widget.state.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(covariant ProfilePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.state, widget.state)) {
      oldWidget.state.removeListener(_onChanged);
      widget.state.addListener(_onChanged);
    }
    final oldFlag = oldWidget.kitchenFlag ?? KitchenFeatureFlag.instance;
    final newFlag = widget.kitchenFlag ?? KitchenFeatureFlag.instance;
    if (!identical(oldFlag, newFlag)) {
      oldFlag.removeListener(_onChanged);
      _kitchenFlag = newFlag;
      _kitchenFlag.addListener(_onChanged);
      _kitchenFlag.ensureLoaded();
    }
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _kitchenFlag.removeListener(_onChanged);
    widget.state.removeListener(_onChanged);
    super.dispose();
  }

  void _open(Widget page) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  /// v2.3 H2/H4：「个人工具 → 查看全部」打开与首页「全部功能」同一套目录，
  /// 并直达「个人」分组；设置仍留在下方独立的「个人设置」区块。
  Future<void> _openPersonalTools() {
    return openFeatureDirectoryPage(
      context,
      state: _s,
      initialSection: FeatureDirectorySections.personal,
      kitchenFlag: _kitchenFlag,
    );
  }

  /// 「我的」里重新查看首次个人工具推荐（关闭后首页不再出现，这里仍能看到）。
  String _personalToolsSummary() {
    final suggestion = pickPersonalToolSuggestion(
      role: featureRoleOfScene(_s.sceneMode),
      kitchenEnabled: _kitchenFlag.enabled,
      favoriteKeys: const <String>[],
    );
    if (suggestion == null) return '个人 / 家庭 / 学习与工作 / 管理，一站找齐';
    return '看看个人工具：${suggestion.title}';
  }

  /// v1.8.1 §2.4：管理员控制台入口（宿主可注入 [ProfilePage.onOpenAdminConsole]，缺省直接 push）。
  void _openAdminConsole() {
    final cb = widget.onOpenAdminConsole;
    if (cb != null) {
      cb();
      return;
    }
    _open(AdminConsolePage(state: _s));
  }

  static const Map<String, String> _themeLabels = {
    'blue': '跟随模板',
    'indigo': '暮蓝',
    'amber': '琥珀橙',
    'rose': '陶红',
    'slate': '石墨灰',
  };

  static const Map<String, String> _sceneLabels = {
    'student': '学生模式',
    'standard': '标准模式',
    'elder': '长辈大字模式',
    'work': '工作模式',
    'shift': '轮班模式',
    'family': '家庭模式',
    'personal': '个人模式',
  };

  static String _shortSyncTime(String raw) {
    final t = raw.trim();
    if (t.length >= 16) return t.substring(11, 16);
    return t;
  }

  String _appearanceSummary(AppState s) {
    final theme = _themeLabels[s.themeKey] ?? '默认配色';
    final mode = s.darkMode ? '深色' : '浅色';
    final font = (s.fontScale * 100).round();
    final scene = _sceneLabels[s.sceneMode];
    final base = '$theme · $mode · 字号 $font%';
    return scene == null ? base : '$base · $scene';
  }

  String _connectionSummary(AppState s) {
    if (!s.isConfigured) return '未连接 · 配置服务器地址与 API Key';
    final uri = Uri.tryParse(s.serverUrl.trim());
    final host = (uri != null && uri.host.isNotEmpty)
        ? (uri.hasPort ? '${uri.host}:${uri.port}' : uri.host)
        : s.serverUrl.trim();
    if(s.currentMember==null&&s.displayMemberId!=null)return '已配置 $host';
    return '已连接 $host';
  }

  String _diagnosticsSummary(AppState s) {
    final version = 'v${normalizeVersion(kAppVersion)}';
    if (!s.isConfigured) return '$version · 未连接';
    if (s.isSyncing) return '$version · 同步中…';
    if (s.failedOutboxCount > 0) return '$version · ${s.failedOutboxCount} 项待重试';
    if (s.pendingOutboxCount > 0) return '$version · ${s.pendingOutboxCount} 项待同步';
    if(s.currentMember==null&&s.displayMemberId!=null)return '$version · 待验证';
    if (s.lastSyncTime != null) return '$version · 已同步';
    return '$version · 等待首次同步';
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    // v1.7：登记当前 AppState，供无参构造的新页面（首页偏好 / 本周视图）回退使用。
    AppStateRegistry.current = s;

    return Scaffold(
      appBar: AppBar(
        title: const Text('我的'),
        actions: [
IconButton(tooltip:'消息中心',icon:const Icon(Icons.notifications_outlined,size:21),onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>MessageCenterPage(state:s)))),
          // v2.3 §13.3：系统健康与数据体检入口（不新增一级页卡片/行，保持 3 区块结构）。
          IconButton(
            key: const ValueKey('profile_v23_health_entry'),
            tooltip: '系统健康',
            icon: const Icon(Icons.monitor_heart_outlined),
            onPressed: () => _open(HealthCenterPage(state: s)),
          ),
          // v1.6 §13.5：家庭意见箱入口（成员看自己的提交与状态；管理员另在控制台查看全部）。
          IconButton(
            key: const ValueKey('profile_v23_feedback_inbox'),
            tooltip: '家庭意见箱',
            icon: const Icon(Icons.inbox_outlined),
            onPressed: () => _open(FamilyFeedbackInboxPage(state: s)),
          ),
          IconButton(
            key: const ValueKey('profile_v20_settings_search'),
            tooltip: '搜索全部设置',
            icon: const Icon(Icons.manage_search_rounded),
            onPressed: () => _open(SettingsSearchPage(state: s)),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: SingleChildScrollView(
          key: const ValueKey('profile_v18_root_list'),
          physics: const ClampingScrollPhysics(),
          // 紧凑一屏布局：常规手机屏一屏完整展示无需滑动，小屏/大字仍安全可滚不溢出。
          padding: const EdgeInsets.fromLTRB(14, 2, 14, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // ── 区块 1：个人名片卡 ─────────────────────────────
              _IdentityCard(
                state: s,
                onTap: () => _open(ConnectionAndAccountPage(state: s)),
              ),
              const SizedBox(height: 8),

              // ── 快捷入口行：管理员并排「个人工具 + 管理员控制台」，普通成员单行「个人工具」 ──
              if (s.isAdmin)
                Row(
                  children: [
                    Expanded(
                      child: _ProfileQuickTile(
                        key: const ValueKey('profile_personal_tools_card'),
                        tapKey: const ValueKey('profile_personal_tools_entry'),
                        icon: Icons.widgets_outlined,
                        title: '个人工具',
                        subtitle: '全部功能直达',
                        onTap: _openPersonalTools,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _ProfileQuickTile(
                        key: const ValueKey('admin_console_entry'),
                        icon: Icons.admin_panel_settings_outlined,
                        title: '管理员控制台',
                        subtitle: '成员 · AI · 运维',
                        highlight: true,
                        onTap: _openAdminConsole,
                      ),
                    ),
                  ],
                )
              else
                SettingsCard(
                  key: const ValueKey('profile_personal_tools_card'),
                  children: [
                    SettingsRow(
                      key: const ValueKey('profile_personal_tools_entry'),
                      compact: true,
                      icon: Icons.widgets_outlined,
                      title: '个人工具',
                      summary: _personalToolsSummary(),
                      onTap: _openPersonalTools,
                    ),
                  ],
                ),

              // ── 家庭协作与计划：采购/取件、空闲/任务/出行、财务与售后统一入口 ──
              SettingsCard(
                key: const ValueKey('profile_family_plan_card'),
                children: [
                  SettingsRow(
                    key: const ValueKey('profile_family_plan_entry'),
                    compact: true,
                    icon: Icons.family_restroom_outlined,
                    title: '家庭协作与计划',
                    summary: '采购 · 空闲 · 任务 · 出行 · 财务与售后',
                    onTap: () => _open(FamilyPlanHubPage(state: s)),
                  ),
                ],
              ),

              // ── 区块 2：核心个人设置（4 行）────────────────────
              const SettingsSectionLabel('个人设置', compact: true),
              SettingsCard(
                key: const ValueKey('profile_v18_core_section'),
                children: [
                  SettingsRow(
                    key: const ValueKey('profile_v18_appearance_row'),
                    compact: true,
                    icon: Icons.palette_outlined,
                    title: '外观与首页',
                    summary: _appearanceSummary(s),
                    onTap: () => _open(AppearanceHomeSettingsPage(state: s)),
                  ),
                  SettingsRow(
                    key: const ValueKey('profile_v18_privacy_row'),
                    compact: true,
                    icon: Icons.lock_outline_rounded,
                    title: '家庭共享与隐私',
                    summary:
                        '厨房${_kitchenFlag.enabled ? '显示' : '隐藏'} · 家庭共享开关与历史收回',
                    onTap: () => _open(
                      PrivacySharingSettingsPage(
                        state: s,
                        kitchenFlag: _kitchenFlag,
                      ),
                    ),
                  ),
                  SettingsRow(
                    key: const ValueKey('profile_v18_ai_row'),
                    compact: true,
                    icon: Icons.auto_awesome_outlined,
                    title: 'AI 助手与记忆',
                    summary: s.isAdmin
                        ? 'AI 人设、记忆与个人 Key · 管理员路由'
                        : 'AI 人设、记忆与个人 Key',
                    onTap: () => _open(
                      AiAssistantSettingsPage(
                        state: s,
                        onOpenLlmAdmin: widget.onOpenLlmAdmin,
                      ),
                    ),
                  ),
                  SettingsRow(
                    key: const ValueKey('profile_v18_reminder_row'),
                    compact: true,
                    icon: Icons.notifications_none_rounded,
                    title: '提醒与自动记账',
                    summary: '通知与权限 · 支付监听 · 分类规则',
                    onTap: () =>
                        _open(ReminderAutorecordSettingsPage(state: s)),
                  ),
                ],
              ),

              // ── 区块 3：系统与数据（3 行）──────────────────────
              const SettingsSectionLabel('系统与数据', compact: true),
              SettingsCard(
                key: const ValueKey('profile_v18_system_section'),
                children: [
                  SettingsRow(
                    key: const ValueKey('profile_v18_backup_row'),
                    compact: true,
                    icon: Icons.backup_outlined,
                    title: '数据备份与导出',
                    summary: '导出 JSON / 账单 CSV · 云端快照',
                    onTap: () => _open(BackupExportPage(state: s)),
                  ),
                  SettingsRow(
                    key: const ValueKey('profile_v18_connection_row'),
                    compact: true,
                    icon: Icons.dns_outlined,
                    title: '服务器连接与切换',
                    summary: _connectionSummary(s),
                    onTap: () => _open(ConnectionAndAccountPage(state: s)),
                  ),
                  SettingsRow(
                    key: const ValueKey('profile_v18_diagnostics_row'),
                    compact: true,
                    icon: Icons.sync_outlined,
                    title: '版本与同步诊断',
                    summary: _diagnosticsSummary(s),
                    onTap: () => _open(VersionSyncDiagnosticsPage(state: s)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 个人名片卡：头像 + 昵称 + 家庭角色 + 在线/同步状态；整卡可点进入账号与家庭成员管理。
class _IdentityCard extends StatelessWidget {
  const _IdentityCard({required this.state, required this.onTap});

  final AppState state;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = state;
    final member = s.currentMember;
    final localId = s.displayMemberId;
    final identity =
        member ??
        (localId == null ? null : s.familyMembers.where((m) => m['id'] == localId).firstOrNull);
    final rawName = (identity?['name'] ?? '').toString().trim();
    final configured = s.isConfigured;
    final displayName = rawName.isNotEmpty
        ? rawName
        : (configured ? 'LifeOS 用户' : '未连接账号');

    final String roleText;
    if (member == null) {
      roleText = configured ? '本地缓存' : '未连接';
    } else if (s.isAdmin) {
      roleText = '管理员';
    } else {
      roleText = '家庭成员';
    }
    final isAdminRole = member != null && s.isAdmin;

    final String statusText;
    final Color statusColor;
    if (!configured) {
      statusText = '未连接 · 点此配置服务器与个人 Key';
      statusColor = cs.onSurfaceVariant;
    } else if (s.isSyncing) {
      statusText = '同步中…';
      statusColor = cs.primary;
    } else if (s.failedOutboxCount > 0) {
      statusText = '${s.failedOutboxCount} 项待重试 · 点此查看同步诊断';
      statusColor = kWarning;
    } else if (s.pendingOutboxCount > 0) {
      statusText = '${s.pendingOutboxCount} 项待同步';
      statusColor = kWarning;
    } else if (member == null) {
      statusText = s.lastSyncTime == null
          ? '等待验证身份'
          : '上次同步 ${_ProfilePageState._shortSyncTime(s.lastSyncTime!)} · 待验证';
      statusColor = cs.onSurfaceVariant;
    } else if (s.lastSyncTime != null) {
      statusText = '在线 · 已同步 ${_ProfilePageState._shortSyncTime(s.lastSyncTime!)}';
      statusColor = kSuccess;
    } else {
      statusText = '在线 · 等待首次同步';
      statusColor = kSuccess;
    }

    final avatarUrl = (identity?['avatar_url'] ?? '').toString().trim();
    Widget avatar;
    if (avatarUrl.isNotEmpty || rawName.isNotEmpty) {
      avatar = MemberAvatar(
        name: rawName.isNotEmpty ? rawName : '用户',
        avatarUrl: avatarUrl.isNotEmpty ? avatarUrl : null,
        state: s,
        radius: 21,
        backgroundColor: cs.primaryContainer,
        foregroundColor: cs.onPrimaryContainer,
      );
    } else {
      avatar = Container(
        width: 42,
        height: 42,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest,
          shape: BoxShape.circle,
        ),
        child: Icon(Icons.person_outline_rounded,
            size: 22, color: cs.onSurfaceVariant),
      );
    }

    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: cs.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kRadiusCard),
        side: BorderSide(color: kCardBorder(cs)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey('profile_v18_account_card'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 9, 10, 9),
          child: Row(
            children: [
              avatar,
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 17,
                              height: 1.25,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: isAdminRole
                                ? cs.primaryContainer
                                : cs.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            roleText,
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 11,
                              height: 1.3,
                              fontWeight: FontWeight.w600,
                              color: isAdminRole
                                  ? cs.onPrimaryContainer
                                  : cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Row(
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: statusColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            statusText,
                            key: const ValueKey('profile_v18_sync_status'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.3,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              if (configured && member != null)
                IconButton(
                  key: const ValueKey('profile_edit_identity_btn'),
                  tooltip: '自定义名称与头像',
                  icon: Icon(Icons.edit_outlined, size: 20, color: cs.primary),
                  onPressed: () => _showEditProfileDialog(context, s),
                ),
              Icon(
                Icons.chevron_right_rounded,
                size: 22,
                color: cs.onSurfaceVariant.withValues(alpha: 0.7),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 紧凑并排快捷卡：管理员视图下并排承载「个人工具」与「管理员控制台」，节省纵向空间。
class _ProfileQuickTile extends StatelessWidget {
  const _ProfileQuickTile({
    super.key,
    this.tapKey,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.highlight = false,
  });

  final Key? tapKey;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: highlight
          ? cs.primaryContainer.withValues(alpha: 0.55)
          : cs.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kRadiusCard),
        side: BorderSide(
          color: highlight
              ? cs.primary.withValues(alpha: 0.35)
              : kCardBorder(cs),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: tapKey,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          child: Row(
            children: [
              Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: highlight ? 0.16 : 0.10),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(icon, size: 18, color: cs.primary),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 1.5),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.2,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// v2.5.2：自定义名称与头像弹窗（支持相册选图、拍照、恢复默认头像；保存后自动同步到家人聊天与家庭成员列表）。
Future<void> _showEditProfileDialog(BuildContext context, AppState state) async {
  final current = state.currentMember;
  final nameCtrl = TextEditingController(
    text: (current?['name'] ?? '').toString().trim(),
  );
  String? pickedBase64;
  String? pickedMime;
  List<int>? previewBytes;
  bool clearAvatar = false;
  bool saving = false;
  String? errText;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) {
        final cs = Theme.of(ctx).colorScheme;
        final existingUrl = clearAvatar
            ? ''
            : (current?['avatar_url'] ?? '').toString().trim();

        Future<void> pick(ImageSource src) async {
          try {
            final picker = ImagePicker();
            final file = await picker.pickImage(
              source: src,
              maxWidth: 512,
              maxHeight: 512,
              imageQuality: 82,
            );
            if (file == null) return;
            final bytes = await file.readAsBytes();
            if (bytes.isEmpty) return;
            final lower = file.name.toLowerCase();
            final mime = lower.endsWith('.png')
                ? 'image/png'
                : (lower.endsWith('.webp') ? 'image/webp' : 'image/jpeg');
            setS(() {
              previewBytes = bytes;
              pickedBase64 = base64Encode(bytes);
              pickedMime = mime;
              clearAvatar = false;
              errText = null;
            });
          } catch (e) {
            setS(() => errText = '选择图片失败：$e');
          }
        }

        return AlertDialog(
          title: const Text('自定义名称与头像'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (previewBytes != null)
                  ClipOval(
                    child: Image.memory(
                      Uint8List.fromList(previewBytes!),
                      width: 72,
                      height: 72,
                      fit: BoxFit.cover,
                    ),
                  )
                else
                  MemberAvatar(
                    name: nameCtrl.text.trim().isNotEmpty
                        ? nameCtrl.text.trim()
                        : '用户',
                    avatarUrl: existingUrl.isNotEmpty ? existingUrl : null,
                    state: state,
                    radius: 36,
                    backgroundColor: cs.primaryContainer,
                    foregroundColor: cs.onPrimaryContainer,
                  ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: WrapAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      onPressed: saving ? null : () => pick(ImageSource.gallery),
                      icon: const Icon(Icons.photo_library_outlined, size: 16),
                      label: const Text('相册选图'),
                    ),
                    OutlinedButton.icon(
                      onPressed: saving ? null : () => pick(ImageSource.camera),
                      icon: const Icon(Icons.photo_camera_outlined, size: 16),
                      label: const Text('拍照'),
                    ),
                    if (existingUrl.isNotEmpty || previewBytes != null)
                      TextButton(
                        onPressed: saving
                            ? null
                            : () => setS(() {
                                previewBytes = null;
                                pickedBase64 = null;
                                pickedMime = null;
                                clearAvatar = true;
                              }),
                        child: const Text('恢复默认'),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: nameCtrl,
                  maxLength: 30,
                  decoration: const InputDecoration(
                    labelText: '自定义名称（家人聊天同步显示）',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (errText != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    errText!,
                    style: TextStyle(fontSize: 12, color: cs.error),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: saving
                  ? null
                  : () async {
                      final nextName = nameCtrl.text.trim();
                      if (nextName.isEmpty) {
                        setS(() => errText = '名称不能为空');
                        return;
                      }
                      setS(() {
                        saving = true;
                        errText = null;
                      });
                      try {
                        await state.updateMyProfile(
                          name: nextName,
                          avatarBase64: pickedBase64,
                          avatarMime: pickedMime,
                          clearAvatar: clearAvatar,
                        );
                        if (ctx.mounted) Navigator.pop(ctx);
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('已保存名称与头像，家人聊天已同步生效')),
                          );
                        }
                      } catch (e) {
                        if (ctx.mounted) {
                          setS(() {
                            saving = false;
                            errText = '保存失败：$e';
                          });
                        }
                      }
                    },
              child: Text(saving ? '保存中…' : '保存'),
            ),
          ],
        );
      },
    ),
  );
  nameCtrl.dispose();
}
