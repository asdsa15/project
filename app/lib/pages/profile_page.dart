import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/admin_key_vault.dart';
import '../services/app_state.dart';
import '../services/native_bridge.dart';
import '../services/reminders.dart';
import '../utils/app_version.dart';
import 'ai_settings_page.dart';
import 'trends_page.dart';
import 'weekly_report_detail_page.dart';

class ProfilePage extends StatefulWidget {
  final AppState state;
  const ProfilePage({super.key, required this.state});

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  late TextEditingController _urlCtrl;
  late TextEditingController _keyCtrl;
  String? _statusMsg;
  List<Map<String, dynamic>> _members = [];
  Map<String, String> _vaultKeys = {};
  bool _hasUsagePerm = false;
  bool _hasNotifPerm = false;

  @override
  void initState() {
    super.initState();
    _urlCtrl = TextEditingController(text: widget.state.serverUrl);
    _keyCtrl = TextEditingController(text: widget.state.apiKey);
    widget.state.addListener(_onStateChanged);
    _loadVault();
    if (widget.state.isAdmin) _loadMembers();
    _refreshPermissions();
  }

  void _onStateChanged() {
    if (!mounted) return;
    // 解决冷启动异步加载 SharedPreferences 后输入框仍为空导致误清空 Key 的问题
    if (_keyCtrl.text.isEmpty && widget.state.apiKey.isNotEmpty) {
      _keyCtrl.text = widget.state.apiKey;
    }
    if ((_urlCtrl.text.isEmpty ||
            _urlCtrl.text == 'http://100.115.133.107:3000') &&
        widget.state.serverUrl.isNotEmpty &&
        _urlCtrl.text != widget.state.serverUrl) {
      _urlCtrl.text = widget.state.serverUrl;
    }
    if (widget.state.isAdmin && _members.isEmpty) {
      _loadMembers();
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    _urlCtrl.dispose();
    _keyCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadVault() async {
    final v = await AdminKeyVault.loadAll();
    if (mounted) setState(() => _vaultKeys = v);
  }

  Future<void> _refreshPermissions() async {
    final u = await NativeBridge.hasUsagePermission();
    final n = await NativeBridge.hasNotificationPermission();
    if (mounted) {
      setState(() {
        _hasUsagePerm = u;
        _hasNotifPerm = n;
      });
    }
  }

  Future<void> _saveAndTest() async {
    final effectiveKey = _keyCtrl.text.trim().isNotEmpty
        ? _keyCtrl.text.trim()
        : widget.state.apiKey.trim();
    if (effectiveKey.isNotEmpty && _keyCtrl.text.trim().isEmpty) {
      _keyCtrl.text = effectiveKey;
    }
    await widget.state.saveConnection(url: _urlCtrl.text, key: effectiveKey);
    setState(() => _statusMsg = '正在测试连接…');
    try {
      final msg = await widget.state.testConnection();
      await widget.state.syncAll();
      if (widget.state.isAdmin) {
        final myId = widget.state.currentMember?['id']?.toString();
        if (myId != null && myId.isNotEmpty) {
          await AdminKeyVault.saveKey(myId, _keyCtrl.text.trim());
          await _loadVault();
        }
        await _loadMembers();
      }
      if (mounted) setState(() => _statusMsg = msg);
    } catch (e) {
      if (mounted) setState(() => _statusMsg = '连接失败：$e');
    }
  }

  Future<void> _importInviteFromClipboard() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clip?.text ?? '';
    final parsed = AdminKeyVault.parseInviteCode(raw);
    if (parsed == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('剪贴板中未找到有效的 LIFEOS-INVITE 邀请码，请先复制管理员发来的邀请码'),
          ),
        );
      }
      return;
    }
    _urlCtrl.text = parsed['url']!;
    _keyCtrl.text = parsed['key']!;
    await _saveAndTest();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已自动导入「${parsed['name']}」配置并完成连接')),
      );
    }
  }

  Future<void> _loadMembers() async {
    try {
      final list = await widget.state.client.listMembers();
      if (mounted) setState(() => _members = list);
    } catch (_) {}
  }

  Future<void> _showKeySheet({
    required String memberName,
    required String apiKey,
    required String title,
  }) async {
    final invite = AdminKeyVault.buildInviteCode(
      serverUrl: widget.state.serverUrl,
      apiKey: apiKey,
      memberName: memberName,
    );
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '方式一（推荐）：复制下方「一键邀请码」微信发给家人，对方在 App 点「粘贴邀请码一键配置」即可，无需手输：',
              ),
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Theme.of(ctx).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  invite,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
              ),
              const SizedBox(height: 12),
              const Text('方式二：单独 API Key（已自动缓存在本机管理员分管中心，随时可查）：'),
              const SizedBox(height: 6),
              SelectableText(
                apiKey,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: apiKey));
              ScaffoldMessenger.of(ctx)
                  .showSnackBar(const SnackBar(content: Text('已复制 API Key')));
            },
            child: const Text('仅复制 Key'),
          ),
          FilledButton.icon(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: invite));
              ScaffoldMessenger.of(ctx).showSnackBar(
                const SnackBar(content: Text('已复制一键邀请码，直接发给家人即可')),
              );
            },
            icon: const Icon(Icons.copy, size: 16),
            label: const Text('复制邀请码'),
          ),
        ],
      ),
    );
  }

  Future<void> _addMember() async {
    final nameCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新增家庭成员'),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          decoration: const InputDecoration(labelText: '成员称呼（如 妈妈 / 伴侣）'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('生成密钥'),
          ),
        ],
      ),
    );
    if (ok != true || nameCtrl.text.trim().isEmpty) return;

    final created = await widget.state.client.createMember(
      nameCtrl.text.trim(),
    );
    final memberId = created['id'].toString();
    final key = created['api_key'].toString();
    await AdminKeyVault.saveKey(memberId, key);
    await _loadVault();
    await _loadMembers();
    await _showKeySheet(
      memberName: created['name'].toString(),
      apiKey: key,
      title: '已分配「${created['name']}」的密钥',
    );
  }

  Future<void> _rotateKey(Map<String, dynamic> m) async {
    final id = m['id'].toString();
    final name = m['name'].toString();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('重置「$name」的密钥？'),
        content: const Text('重置后旧密钥立即失效，该成员的历史待办和账单全部保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认重置'),
          ),
        ],
      ),
    );
    if (ok != true) return;

    final res = await widget.state.client.rotateMemberKey(id);
    final newKey = res['api_key'].toString();
    await AdminKeyVault.saveKey(id, newKey);
    await _loadVault();
    await _loadMembers();
    await _showKeySheet(
      memberName: name,
      apiKey: newKey,
      title: '已为「$name」生成新密钥',
    );
  }

  Future<void> _toggleMemberActive(Map<String, dynamic> m) async {
    final id = m['id'].toString();
    final currentlyActive = m['is_active'] == 1;
    await widget.state.client.updateMember(id, isActive: !currentlyActive);
    await _loadMembers();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            currentlyActive
                ? '已暂停「${m['name']}」的访问权限'
                : '已恢复「${m['name']}」的访问权限',
          ),
        ),
      );
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 切换场景模式：本地立即生效并由 AppState 持久化/云端同步；同步失败时诚实提示（本地已保存）。
  Future<void> _applySceneMode(String modeKey, String label) async {
    final s = widget.state;
    try {
      await s.saveMemberSettings(nextSceneMode: modeKey);
      _toast('已切换为「$label」并同步，字号自动设为 ${(s.fontScale * 100).round()}%');
    } catch (e) {
      _toast('「$label」已在本机生效，云端同步失败：$e');
    }
  }

  /// 调整字号：0.9 小号 / 1.0 标准 / 1.15 大号 / 1.3 特大，写 AppState.saveMemberSettings 持久化。
  Future<void> _applyFontScale(double scale, String label) async {
    final s = widget.state;
    try {
      await s.saveMemberSettings(nextFontScale: scale);
      _toast('字号已设为「$label」${(scale * 100).round()}% 并同步');
    } catch (e) {
      _toast('字号「$label」已在本机生效，云端同步失败：$e');
    }
  }

  /// 检查更新：拉服务端 /api/app/version，与本地 [kAppVersion] 真实比较后给出结论。
  Future<void> _checkUpdate() async {
    try {
      final v = await widget.state.client.getAppVersion();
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
                        style: const TextStyle(fontWeight: FontWeight.w600, height: 1.4),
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
                    style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant),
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

  /// 切换账号/断开当前账号：确认后清掉当前 Key 与本机业务缓存，保留服务器地址方便直接填新邀请码。
  Future<void> _switchAccount() async {
    final s = widget.state;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('切换账号？'),
        content: const Text('将退出当前账号：清空本机缓存的简报、账单、待办等数据与已保存的 Key，并取消本机提醒。服务器上的数据不会删除。之后在下方粘贴新账号的邀请码或输入 Key 即可重新连接。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认切换'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await s.saveConnection(url: s.serverUrl, key: '');
      if (!mounted) return;
      _keyCtrl.clear();
      setState(() => _statusMsg = '已退出当前账号，请粘贴新账号的邀请码或输入 Key 后点「保存并测试连接」。');
      _toast('已切换账号并清空本机缓存');
    } catch (e) {
      _toast('切换账号失败：$e');
    }
  }

  /// 吊销成员（不可恢复）：先二次确认，再调用服务端并清掉本机保存的明文密钥。
  Future<void> _revokeMember(Map<String, dynamic> m) async {
    final id = m['id'].toString();
    final name = m['name'].toString();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('吊销「$name」？'),
        content: const Text('吊销后该成员的密钥立即永久失效，无法再登录、同步或访问共享数据；此操作不可恢复，历史数据会保留在服务端。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认吊销'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await widget.state.client.revokeMember(id);
      await AdminKeyVault.removeKey(id);
      await _loadVault();
      await _loadMembers();
      _toast('已吊销「$name」并移除本机保存的密钥');
    } catch (e) {
      _toast('吊销失败：$e');
    }
  }

  Future<void> _configureReminders() async {
    final s = widget.state;
    final enabled = reminderTypes(s.memberSettings);
    final quiet = s.memberSettings?['quiet_hours']?.toString() ?? '22:00-08:00';
    final parts = quiet.split('-');
    int hour(String p, int fallback) =>
        (int.tryParse(p.split(':').first) ?? fallback).clamp(0, 23);
    int start = hour(parts.first, 22), end = hour(parts.last, 8);
    String label(int n) => "${n.toString().padLeft(2, '0')}:00";
    final save = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => AlertDialog(
          title: const Text('日常提醒'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('同步后在本机安排。静默时段内的提醒顺延，系统省电可能造成延迟。用药和轮值每次排未来 30 天。'),
                for (final e in reminderLabels.entries)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(e.value),
                    value: enabled.contains(e.key),
                    onChanged: (v) => update(() {
                      if (v == true) {
                        enabled.add(e.key);
                      } else {
                        enabled.remove(e.key);
                      }
                    }),
                  ),
                const Text('静默时段（起止相同表示关闭）'),
                Wrap(
                  spacing: 12,
                  children: [
                    for (final first in [true, false])
                      DropdownButton<int>(
                        value: first ? start : end,
                        items: [
                          for (int i = 0; i < 24; i++)
                            DropdownMenuItem(value: i, child: Text(label(i))),
                        ],
                        onChanged: (v) => update(() {
                          if (first) {
                            start = v!;
                          } else {
                            end = v!;
                          }
                        }),
                      ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (save != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final ok = await s.saveReminders(
        enabled,
        '${label(start)}-${label(end)}',
      );
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            ok || enabled.isEmpty ? '提醒设置已保存' : '设置已保存，请允许 LifeOS 发送通知',
          ),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('提醒设置未完成：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final latestReport = s.reports.isNotEmpty ? s.reports.first : null;

    return Scaffold(
      appBar: AppBar(title: const Text('复盘与设置')),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: [
          // 1. 精简 AI 个人周报入口卡（点击新开独立页面，不占满设置页）
          Card(
            child: ListTile(
              leading: Icon(
                Icons.auto_stories_outlined,
                color: Theme.of(context).colorScheme.primary,
              ),
              title: const Text('AI 个人周报（仅本人可见）'),
              subtitle: Text(
                latestReport == null
                    ? '每周日 21:00 自动生成，点击查看或立即生成'
                    : '最新一期：${latestReport['week_start_date']}（共 ${s.reports.length} 期）',
              ),
              trailing: FilledButton.tonal(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => WeeklyReportDetailPage(state: s),
                  ),
                ),
                child: const Text('查看周报'),
              ),
            ),
          ),

          // 1.4.7：AI 助手设置（每个成员可填自己的大模型 API Key）
          Card(
            child: ListTile(
              leading: Icon(
                Icons.smart_toy_outlined,
                color: Theme.of(context).colorScheme.primary,
              ),
              title: const Text('AI 助手设置'),
              subtitle: const Text('每个人可用自己的大模型 API Key'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => AiSettingsPage(client: s.client),
                ),
              ),
            ),
          ),

          Card(
            child: ListTile(
              leading: Icon(
                Icons.show_chart,
                color: Theme.of(context).colorScheme.primary,
              ),
              title: const Text('趋势与预算'),
              subtitle: Text('已记录 ${s.metrics.length} 天个人作息与屏幕数据 · 含本月预算'),
              trailing: FilledButton.tonal(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => TrendsPage(state: s)),
                ),
                child: const Text('查看趋势'),
              ),
            ),
          ),

          // 1.5 外观主题与场景模式（云端同步）
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        '主题配色与场景模式',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const Spacer(),
                      Row(
                        children: [
                          const Icon(Icons.dark_mode_outlined, size: 18),
                          Switch(
                            value: s.darkMode,
                            onChanged: (v) => s.setTheme(nextDarkMode: v),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      for (final item in const [
                        ('blue', '晴空蓝', Color(0xFF2563EB)),
                        ('indigo', '暮光紫', Color(0xFF4F46E5)),
                        ('amber', '琥珀橙', Color(0xFFD97706)),
                        ('rose', '玫瑰红', Color(0xFFE11D48)),
                        ('slate', '石墨灰', Color(0xFF334155)),
                      ])
                        ChoiceChip(
                          avatar: CircleAvatar(
                            backgroundColor: item.$3,
                            radius: 7,
                          ),
                          label: Text(
                            item.$2,
                            style: const TextStyle(fontSize: 12),
                          ),
                          selected: s.themeKey == item.$1,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => s.setTheme(nextThemeKey: item.$1),
                        ),
                    ],
                  ),
                  const Divider(height: 20),
                  Text(
                    '场景模式（决定首页重点关注内容，并联动默认字号）',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      for (final mode in [
                        ('student', '学生模式'),
                        ('standard', '标准模式'),
                        ('elder', '长辈大字模式'),
                      ])
                        ChoiceChip(
                          label: Text(mode.$2),
                          selected: s.sceneMode == mode.$1,
                          onSelected: (_) => _applySceneMode(mode.$1, mode.$2),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '字号（全 App 即时生效，当前 ${(s.fontScale * 100).round()}%）',
                          style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () => _applyFontScale(1.0, '标准'),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        child: const Text('恢复标准', style: TextStyle(fontSize: 12)),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      for (final size in const [
                        (0.9, '小号'),
                        (1.0, '标准'),
                        (1.15, '大号'),
                        (1.3, '特大'),
                      ])
                        ChoiceChip(
                          label: Text(size.$2),
                          selected: (s.fontScale - size.$1).abs() < 0.02,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => _applyFontScale(size.$1, size.$2),
                        ),
                    ],
                  ),
                  const Divider(height: 16),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    secondary: const Icon(Icons.watch_outlined),
                    title: const Text('开启作息与屏幕监测'),
                    subtitle: const Text('可接入系统使用时长或后续同步手环/Health Connect'),
                    value: s.enableMetricsTracking,
                    onChanged: (v) => s.setEnableMetricsTracking(v),
                  ),
                ],
              ),
            ),
          ),

          // 1.6 数据导出与云端快照备份（P0 地基）
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '数据导出与备份',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    '仅导出当前账号可见数据；服务端每日 03:00 自动执行 VACUUM INTO 备份（保留 14 份）。',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: s.isConfigured
                            ? () async {
                                try {
                                  final jsonText = await s.client.exportData(
                                    format: 'json',
                                  );
                                  await Clipboard.setData(
                                    ClipboardData(text: jsonText),
                                  );
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          '已导出全量 JSON（${(jsonText.length / 1024).toStringAsFixed(1)} KB）并复制到剪贴板',
                                        ),
                                      ),
                                    );
                                  }
                                } catch (e) {
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(content: Text('导出失败：$e')),
                                    );
                                  }
                                }
                              }
                            : null,
                        icon: const Icon(Icons.data_object, size: 18),
                        label: const Text('导出 JSON'),
                      ),
                      OutlinedButton.icon(
                        onPressed: s.isConfigured
                            ? () async {
                                try {
                                  final csvText = await s.client.exportData(
                                    format: 'csv',
                                    resource: 'transactions',
                                  );
                                  await Clipboard.setData(
                                    ClipboardData(text: csvText),
                                  );
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          '已导出个人账单 CSV（${csvText.length} 字符）并复制到剪贴板',
                                        ),
                                      ),
                                    );
                                  }
                                } catch (e) {
                                  if (mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(content: Text('导出失败：$e')),
                                    );
                                  }
                                }
                              }
                            : null,
                        icon: const Icon(Icons.table_chart_outlined, size: 18),
                        label: const Text('导出账单 CSV'),
                      ),
                      if (s.isAdmin)
                        FilledButton.tonalIcon(
                          onPressed: s.isConfigured
                              ? () async {
                                  try {
                                    final res = await s.client
                                        .triggerAdminBackup();
                                    if (mounted) {
                                      ScaffoldMessenger.of(
                                        context,
                                      ).showSnackBar(
                                        SnackBar(
                                          content: Text(
                                            '云端快照已生成：${res['file']}（${res['size_bytes']} B）',
                                          ),
                                        ),
                                      );
                                    }
                                  } catch (e) {
                                    if (mounted) {
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                            SnackBar(content: Text('备份失败：$e')),
                                          );
                                    }
                                  }
                                }
                              : null,
                          icon: const Icon(Icons.backup_outlined, size: 18),
                          label: const Text('立即云端快照'),
                        ),
                      OutlinedButton.icon(
                        onPressed: s.isConfigured ? _checkUpdate : null,
                        icon: const Icon(
                          Icons.system_update_outlined,
                          size: 18,
                        ),
                        label: const Text('检查更新'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          // 2. 安卓原生采集权限
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        '安卓原生自动采集',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const Spacer(),
                      IconButton(
                        tooltip: '刷新权限状态',
                        icon: const Icon(Icons.refresh, size: 18),
                        onPressed: _refreshPermissions,
                      ),
                    ],
                  ),
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.notifications_outlined),
                    title: const Text('日常提醒与静默时段'),
                    subtitle: Text(
                      s.currentMember == null
                          ? '请先连接服务器'
                          : '已选择 ${reminderTypes(s.memberSettings).length} 类 · 在本机提醒',
                    ),
                    onTap: s.currentMember == null ? null : _configureReminders,
                    trailing: const Icon(Icons.chevron_right),
                  ),
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      _hasUsagePerm ? Icons.check_circle : Icons.warning_amber,
                    ),
                    title: const Text('屏幕时长采集（使用情况访问）'),
                    subtitle: Text(_hasUsagePerm ? '已授权' : '未授权，点击前往开启'),
                    trailing: TextButton(
                      onPressed: () async {
                        await NativeBridge.openUsageSettings();
                        await _refreshPermissions();
                      },
                      child: const Text('去设置'),
                    ),
                  ),
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      _hasNotifPerm ? Icons.check_circle : Icons.warning_amber,
                    ),
                    title: const Text('微信/支付宝通知记账（本地解析）'),
                    subtitle: Text(
                      _hasNotifPerm ? '已授权，仅提取金额进入待确认队列' : '未授权，点击前往开启',
                    ),
                    trailing: TextButton(
                      onPressed: () async {
                        await NativeBridge.openNotificationSettings();
                        await _refreshPermissions();
                      },
                      child: const Text('去设置'),
                    ),
                  ),
                ],
              ),
            ),
          ),

          // 3. 服务器接入配置（含家人一键粘贴邀请码）
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        '服务器接入配置',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const Spacer(),
                      TextButton.icon(
                        onPressed: _importInviteFromClipboard,
                        icon: const Icon(Icons.content_paste_go, size: 18),
                        label: const Text('粘贴邀请码'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _urlCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Server Base URL',
                      hintText: 'Tailscale 内网地址如 http://100.115.133.107:3000',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _keyCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: '个人 X-API-Key',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _saveAndTest,
                        icon: const Icon(Icons.wifi_tethering),
                        label: const Text('保存并测试连接'),
                      ),
                      OutlinedButton(
                        onPressed: s.isConfigured ? () => s.syncAll() : null,
                        child: const Text('立即同步'),
                      ),
                      OutlinedButton(
                        onPressed: s.isConfigured
                            ? () async {
                                final r = await s.runRulesAndSync();
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(
                                        '规则重算完成：订阅提醒+${r['subTodosCreated']} 证件提醒+${r['certTodosCreated']} 目标更新${r['goalsUpdated']}',
                                      ),
                                    ),
                                  );
                                }
                              }
                            : null,
                        child: const Text('重算目标/提醒'),
                      ),
                      if (s.isConfigured)
                        OutlinedButton.icon(
                          onPressed: _switchAccount,
                          icon: const Icon(Icons.switch_account_outlined, size: 18),
                          label: const Text('切换账号'),
                        ),
                    ],
                  ),
                  if (_statusMsg != null) ...[
                    const SizedBox(height: 8),
                    Text(_statusMsg!, style: const TextStyle(fontSize: 13)),
                  ],
                  if (s.lastSyncTime != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      '最近同步：${s.lastSyncTime}',
                      style: const TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ],
                ],
              ),
            ),
          ),

          // 4. 家庭成员与密钥分管中心（仅管理员可见）
          if (s.isAdmin)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '管理员 · 成员与密钥分管',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const Spacer(),
                        FilledButton.tonalIcon(
                          onPressed: _addMember,
                          icon: const Icon(Icons.person_add_alt, size: 18),
                          label: const Text('分配新成员'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '分配的密钥仅保存在管理员本机，服务端只存哈希。随时可查看邀请码发给家人、重置密钥或暂停访问。',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                    const Divider(height: 16),
                    ..._members.map((m) {
                      final id = m['id'].toString();
                      final name = m['name'].toString();
                      final isSelf = id == s.currentMember?['id'];
                      final isActive = m['is_active'] == 1;
                      final savedKey = _vaultKeys[id];

                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  m['role'] == 'admin'
                                      ? Icons.admin_panel_settings
                                      : Icons.person_outline,
                                  size: 20,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  name,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Chip(
                                  label: Text(
                                    !isActive
                                        ? '已暂停'
                                        : (m['role'] == 'admin' ? '管理员' : '成员'),
                                    style: const TextStyle(fontSize: 11),
                                  ),
                                  visualDensity: VisualDensity.compact,
                                ),
                                const Spacer(),
                                Text(
                                  savedKey != null ? '本机已存密钥' : '未缓存明文',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: savedKey != null
                                        ? Colors.green
                                        : Colors.orange,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: [
                                if (savedKey != null)
                                  OutlinedButton.icon(
                                    onPressed: () => _showKeySheet(
                                      memberName: name,
                                      apiKey: savedKey,
                                      title: '「$name」的密钥与邀请码',
                                    ),
                                    icon: const Icon(
                                      Icons.vpn_key_outlined,
                                      size: 15,
                                    ),
                                    label: const Text('查看/邀请码'),
                                  ),
                                if (!isSelf) ...[
                                  OutlinedButton.icon(
                                    onPressed: () => _rotateKey(m),
                                    icon: const Icon(
                                      Icons.lock_reset,
                                      size: 15,
                                    ),
                                    label: const Text('重置密钥'),
                                  ),
                                  OutlinedButton.icon(
                                    onPressed: () => _toggleMemberActive(m),
                                    icon: Icon(
                                      isActive
                                          ? Icons.pause_circle_outline
                                          : Icons.play_circle_outline,
                                      size: 15,
                                    ),
                                    label: Text(isActive ? '暂停' : '恢复'),
                                  ),
                                  TextButton.icon(
                                    onPressed: () => _revokeMember(m),
                                    icon: const Icon(
                                      Icons.delete_forever,
                                      size: 15,
                                    ),
                                    label: const Text('吊销'),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      );
                    }),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
