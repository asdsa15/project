// v1.8 profile-slim：「账号与家庭成员管理」二级页（ConnectionAndAccountPage）。
//
// 由「我的」一级页的 个人名片卡 与「服务器连接与切换」行进入，承载原 ProfilePage 的：
//  - 服务器接入配置：粘贴邀请码、Server Base URL / 个人 X-API-Key 输入、保存并测试连接、
//    立即同步、重算目标/提醒、切换账号、最近同步时间；
//  - 管理员 · 成员与密钥分管：分配新成员、查看/邀请码、重置密钥、暂停/恢复、吊销成员。
// 全部方法、文案与 key 保持原样，仅把内联长表单移出「我的」一级页。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/admin_key_vault.dart';
import '../../services/app_state.dart';
import '../../services/connection_probe.dart';
import 'settings_ui.dart';

class ConnectionAndAccountPage extends StatefulWidget {
  final AppState state;
  const ConnectionAndAccountPage({super.key, required this.state});

  @override
  State<ConnectionAndAccountPage> createState() =>
      _ConnectionAndAccountPageState();
}

class _ConnectionAndAccountPageState extends State<ConnectionAndAccountPage> {
  late TextEditingController _urlCtrl;
  late TextEditingController _keyCtrl;
  String? _statusMsg;
  bool _probeRunning = false;
  List<Map<String, dynamic>> _members = [];
  Map<String, String> _vaultKeys = {};

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    _urlCtrl = TextEditingController(text: s.serverUrl);
    _keyCtrl = TextEditingController(text: s.apiKey);
    s.addListener(_onStateChanged);
    _loadVault();
    if (s.isAdmin) _loadMembers();
  }

  void _onStateChanged() {
    if (!mounted) return;
    // 解决冷启动异步加载 SharedPreferences 后输入框仍为空导致误清空 Key 的问题
    if (_keyCtrl.text.isEmpty && s.apiKey.isNotEmpty) {
      _keyCtrl.text = s.apiKey;
    }
    if ((_urlCtrl.text.isEmpty ||
            _urlCtrl.text == 'http://100.115.133.107:3000') &&
        s.serverUrl.isNotEmpty &&
        _urlCtrl.text != s.serverUrl) {
      _urlCtrl.text = s.serverUrl;
    }
    if (s.isAdmin && _members.isEmpty) {
      _loadMembers();
    }
  }

  @override
  void dispose() {
    s.removeListener(_onStateChanged);
    _urlCtrl.dispose();
    _keyCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadVault() async {
    final v = await AdminKeyVault.loadAll();
    if (mounted) setState(() => _vaultKeys = v);
  }

  /// 只读探测结果文案（成功：版本/耗时；失败：原因 + 按失败类型的排查提示）。
  String _probeResultText(ConnectionProbeResult res) {
    if (res.ok) {
      final version = res.version ?? '未知';
      final build = (res.buildDate ?? '').trim();
      return '地址可用：服务 v$version${build.isEmpty ? '' : '（$build）'}，'
          '耗时 ${res.elapsedMs} ms（仅检测地址，未验证密钥，未保存）';
    }
    final hint = switch (res.failureKind) {
      'invalid_url' => '请检查地址格式：仅支持 http/https 且需包含主机名',
      'timeout' => '地址无响应：请检查网络 / Tailscale 或服务器是否已启动',
      'network' => '无法连接到该地址：请检查网络与端口',
      'redirect' => '该地址发生了重定向：请填写最终可用的服务地址',
      'http_status' => '地址可达但不是 LifeOS 服务（HTTP ${res.statusCode ?? 0}）',
      'invalid_response' => '服务器返回了非预期内容，可能不是 LifeOS 服务',
      _ => '请检查地址后重试',
    };
    return '连接失败（${res.failureKind ?? 'unknown'}）：${res.message}；$hint';
  }

  /// 「测试连接（不保存）」：仅只读探测输入的地址（最多 6 秒、不带 Key、不改配置/状态）。
  Future<void> _probeOnly() async {
    if (_probeRunning) return;
    final url = _urlCtrl.text.trim();
    setState(() {
      _probeRunning = true;
      _statusMsg = '正在测试地址（最多 6 秒）…';
    });
    ConnectionProbeResult res;
    try {
      res = await s.probeServer(url);
    } catch (e) {
      res = ConnectionProbeResult(
        ok: false,
        baseUrl: url,
        elapsedMs: 0,
        failureKind: 'network',
        message: '网络异常：$e',
      );
    }
    if (!mounted) return;
    setState(() {
      _probeRunning = false;
      _statusMsg = _probeResultText(res);
    });
  }

  /// 切换前有待同步数据时的确认弹窗：列出明细，说明旧数据留在旧账号分区、不发往新地址。
  Future<bool?> _confirmSwitchWithPending(
    ConnectionSwitchPreview p, {
    required bool loggingOut,
  }) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(loggingOut ? '退出登录？' : '切换账号？'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('本机还有尚未同步的数据：'),
              const SizedBox(height: 6),
              Text(
                '· 待发送：${p.outboxPending} 条\n'
                '· 发送失败：${p.outboxFailed} 条\n'
                '· 聊天待发：${p.chatPending} 条（含图片 ${p.chatImages} 条）\n'
                '· 支付待核对：${p.paymentInboxPending} 条',
              ),
              const SizedBox(height: 8),
              const Text(
                '这些数据会保留在旧账号的本机分区里（不会删除），也不会被发送到新账号的服务器地址。切回旧账号并同步后可继续使用或补发。',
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
            child: const Text('仍要切换'),
          ),
        ],
      ),
    );
  }

  Future<void> _saveAndTest() async {
    if (_probeRunning) return;
    final enteredUrl = _urlCtrl.text.trim();
    final effectiveKey = _keyCtrl.text.trim().isNotEmpty
        ? _keyCtrl.text.trim()
        : s.apiKey.trim();
    // 1) 先只读探测用户输入的地址（最多 6 秒、不带 Key、不保存、不改任何状态）。
    setState(() {
      _probeRunning = true;
      _statusMsg = '正在测试地址（最多 6 秒）…';
    });
    ConnectionProbeResult probe;
    try {
      probe = await s.probeServer(enteredUrl);
    } catch (e) {
      probe = ConnectionProbeResult(
        ok: false,
        baseUrl: enteredUrl,
        elapsedMs: 0,
        failureKind: 'network',
        message: '网络异常：$e',
      );
    }
    if (!mounted) return;
    if (!probe.ok && probe.failureKind != 'timeout') {
      // 地址格式/HTTP错误/重定向：直接显示原因并停止，不修改任何配置/数据。
      setState(() {
        _probeRunning = false;
        _statusMsg = _probeResultText(probe);
      });
      return;
    }
    if (!probe.ok && probe.failureKind == 'timeout') {
      // 弱网下快速探测(6s)超时不阻断正式保存/同步，改由长超时+自动重试完成同步。
      setState(() {
        _statusMsg = '快速连接测试超时，正在以长超时模式保存配置并重试同步…';
      });
    }
    if (effectiveKey.isNotEmpty && _keyCtrl.text.trim().isEmpty) {
      _keyCtrl.text = effectiveKey;
    }
    // 2) 切换预览：配置会变化且本机有待同步数据时，先让用户确认。
    final preview = await s.previewConnectionSwitch(
      url: enteredUrl,
      key: effectiveKey,
    );
    if (!mounted) return;
    if (!preview.sameConfig && preview.hasPending) {
      final go = await _confirmSwitchWithPending(
        preview,
        loggingOut: preview.isLogout,
      );
      if (go != true) {
        if (mounted) {
          setState(() {
            _probeRunning = false;
            _statusMsg = '已取消切换：配置与本机数据保持不变';
          });
        }
        return;
      }
    }
    // 3) 保存配置并同步验证密钥（/api/me 确认成员与实例并建立账号分区）。
    try {
      await s.saveConnection(
        url: enteredUrl,
        key: effectiveKey,
        confirmed: true,
      );
      if (!mounted) return;
      setState(() => _statusMsg = '地址可用，正在验证密钥并同步…');
      await s.syncAll();
    } on ConnectionSwitchPendingException catch (e) {
      if (mounted) {
        setState(() {
          _probeRunning = false;
          _statusMsg = e.toString();
        });
      }
      return;
    } catch (e) {
      if (mounted) {
        setState(() {
          _probeRunning = false;
          _statusMsg = '连接失败：$e';
        });
      }
      return;
    }
    if (!mounted) return;
    final member = s.currentMember;
    final name = member?['name'] ?? '未知';
    final role = member?['role'] ?? 'member';
    final version = probe.version ?? '未知';
    setState(() {
      _probeRunning = false;
      _statusMsg = s.lastError != null
          ? '配置已保存，但同步未完成：${s.lastError}'
          : '连接成功（服务 v$version，当前成员：$name [$role]）';
    });
    if (s.isAdmin) {
      final myId = s.currentMember?['id']?.toString();
      if (myId != null && myId.isNotEmpty) {
        await AdminKeyVault.saveKey(myId, _keyCtrl.text.trim());
        await _loadVault();
      }
      await _loadMembers();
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
      final list = await s.client.listMembers();
      if (mounted) setState(() => _members = list);
    } catch (_) {}
  }

  Future<void> _showKeySheet({
    required String memberName,
    required String apiKey,
    required String title,
  }) async {
    final invite = AdminKeyVault.buildInviteCode(
      serverUrl: s.serverUrl,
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

    try {
      final created = await s.client.createMember(nameCtrl.text.trim());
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
    } catch (e) {
      _toast('分配成员失败：$e');
    }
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

    try {
      final res = await s.client.rotateMemberKey(id);
      final newKey = res['api_key'].toString();
      await AdminKeyVault.saveKey(id, newKey);
      await _loadVault();
      await _loadMembers();
      await _showKeySheet(
        memberName: name,
        apiKey: newKey,
        title: '已为「$name」生成新密钥',
      );
    } catch (e) {
      _toast('重置密钥失败：$e');
    }
  }

  Future<void> _toggleMemberActive(Map<String, dynamic> m) async {
    final id = m['id'].toString();
    final currentlyActive = m['is_active'] == 1;
    try {
      await s.client.updateMember(id, isActive: !currentlyActive);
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
    } catch (e) {
      _toast('操作失败：$e');
    }
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 切换账号/退出当前账号：确认后清掉当前 Key 并退出（旧账号数据保留在本机分区），
  /// 保留服务器地址方便直接填新邀请码。
  Future<void> _switchAccount() async {
    final preview = await s.previewConnectionSwitch(url: s.serverUrl, key: '');
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('切换账号？'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '将退出当前账号并清空已保存的 Key（服务器上的数据不会删除）。'
                '旧账号的缓存与待发队列会保留在本机旧账号分区里，不会被删除，也不会发送到之后连接的其它地址；'
                '之后在下方粘贴新账号的邀请码或输入 Key 即可重新连接。',
              ),
              const SizedBox(height: 8),
              Text('本机待同步数据：${preview.summary}'),
              if (preview.hasPending) ...[
                const SizedBox(height: 6),
                const Text('退出后这些数据仍留在旧账号分区，回到旧账号同步时可继续补发。'),
              ],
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
            child: const Text('确认切换'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await s.saveConnection(url: s.serverUrl, key: '', confirmed: true);
      if (!mounted) return;
      _keyCtrl.clear();
      setState(
        () => _statusMsg = '已退出当前账号（旧数据保留在本机旧账号分区，未删除）；请粘贴新账号的邀请码或输入 Key 后点「保存并测试连接」。',
      );
      _toast('已退出当前账号，本机数据已保留在旧账号分区');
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
      await s.client.revokeMember(id);
      await AdminKeyVault.removeKey(id);
      await _loadVault();
      await _loadMembers();
      _toast('已吊销「$name」并移除本机保存的密钥');
    } catch (e) {
      _toast('吊销失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final state = s;
        return SettingsScaffold(
          title: '账号与家庭成员管理',
          children: [
            const SettingsSectionLabel('服务器连接与切换'),
            // 3. 服务器接入配置（含家人一键粘贴邀请码）
            SettingsCard(
              key: const ValueKey('profile_v18_connection_card'),
              padding: const EdgeInsets.all(16),
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '服务器接入配置',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    TextButton.icon(
                      key: const ValueKey('profile_v18_paste_invite'),
                      onPressed: _importInviteFromClipboard,
                      icon: const Icon(Icons.content_paste_go, size: 18),
                      label: const Text('粘贴邀请码'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('profile_v18_server_url_field'),
                  controller: _urlCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Server Base URL',
                    hintText: 'Tailscale 内网地址如 http://100.115.133.107:3000',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('profile_v18_api_key_field'),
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
                      key: const ValueKey('profile_v18_save_and_test'),
                      onPressed: _probeRunning ? null : _saveAndTest,
                      icon: const Icon(Icons.wifi_tethering),
                      label: const Text('保存并测试连接'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('profile_v21_probe_button'),
                      onPressed: _probeRunning ? null : _probeOnly,
                      icon: const Icon(Icons.network_ping, size: 18),
                      label: const Text('测试连接（不保存）'),
                    ),
                    OutlinedButton(
                      onPressed: state.isConfigured ? () => state.syncAll() : null,
                      child: const Text('立即同步'),
                    ),
                    OutlinedButton(
                      onPressed: state.isConfigured
                          ? () async {
                              try {
                                final r = await state.runRulesAndSync();
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(
                                        '规则重算完成：订阅提醒+${r['subTodosCreated']} 证件提醒+${r['certTodosCreated']} 目标更新${r['goalsUpdated']}',
                                      ),
                                    ),
                                  );
                                }
                              } catch (e) {
                                _toast('重算失败：$e');
                              }
                            }
                          : null,
                      child: const Text('重算目标/提醒'),
                    ),
                    if (state.isConfigured)
                      OutlinedButton.icon(
                        key: const ValueKey('profile_v18_switch_account'),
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
                if (state.lastSyncTime != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    '最近同步：${state.lastSyncTime}',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ],
              ],
            ),

            // 4. 家庭成员与密钥分管中心（仅管理员可见）
            if (state.isAdmin) ...[
              const SettingsSectionLabel('管理员 · 成员与密钥'),
              SettingsCard(
                key: const ValueKey('profile_v18_members_card'),
                padding: const EdgeInsets.all(16),
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '管理员 · 成员与密钥分管',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                      FilledButton.tonalIcon(
                        key: const ValueKey('profile_v18_add_member_button'),
                        onPressed: _addMember,
                        icon: const Icon(Icons.person_add_alt, size: 18),
                        label: const Text('分配新成员'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  SettingsNote(
                    '分配的密钥仅保存在管理员本机，服务端只存哈希。随时可查看邀请码发给家人、重置密钥或暂停访问。',
                  ),
                  const Divider(height: 16),
                  if (_members.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Text(
                        '暂无成员列表（连接服务器后自动加载）',
                        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                      ),
                    ),
                  ..._members.map((m) {
                    final id = m['id'].toString();
                    final name = m['name'].toString();
                    final isSelf = id == state.currentMember?['id'];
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
            ],
            const SizedBox(height: 8),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote(
                '服务器地址与个人 Key 只保存在本机；切换账号或退出登录时，旧账号的缓存与待发数据会保留在本机旧账号分区（不删除、不发往新地址），服务器上的数据也不会被删除。',
              ),
            ),
          ],
        );
      },
    );
  }
}
