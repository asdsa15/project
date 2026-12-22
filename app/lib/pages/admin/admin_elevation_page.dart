// v1.6 §13.3 管理员临时提权（会话、二次校验、续期、撤销、结束并生成审计摘要）。
//
// 安全：
//  - API Key 二次校验输入框始终 obscured；只作为 confirm_api_key 放入本次请求体，
//    不落盘、不写日志、不回显；请求结束即清空输入框内容；
//  - 会话只保存在内存 [AdminElevationStore]（不持久化），到期/撤销/结束立即清除；
//  - 提权仅作用于诊断与审计接口，不展示成员私人账本、账单或聊天正文。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/admin_ops_service.dart';
import '../../services/admin_service.dart' show AdminMember;
import '../settings/settings_ui.dart';

class AdminElevationPage extends StatelessWidget {
  const AdminElevationPage({
    super.key,
    this.ops,
    this.store,
    this.members = const <AdminMember>[],
    this.currentMemberId = '',
  });

  final AdminOpsService? ops;
  final AdminElevationStore? store;
  final List<AdminMember> members;
  final String currentMemberId;

  @override
  Widget build(BuildContext context) {
    final service = ops ?? AdminOpsService();
    final elevationStore = store ?? AdminElevationStore.instance;
    return SettingsScaffold(
      title: '管理员提权与审计',
      bodyKey: const ValueKey('admin_elevation_page'),
      children: [
        SettingsCard(
          padding: const EdgeInsets.all(14),
          children: [
            AdminElevationPanel(
              ops: service,
              store: elevationStore,
              members: members,
              currentMemberId: currentMemberId,
            ),
          ],
        ),
        const SizedBox(height: 8),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 4),
          child: SettingsNote(
            '提权会话只保存在内存中（不写入磁盘），到期、撤销或结束会立即失效；'
            '服务器逐次校验角色、用途、目标与有效期。审计日志与导出请从管理员控制台进入。',
          ),
        ),
      ],
    );
  }
}

class AdminElevationPanel extends StatefulWidget {
  const AdminElevationPanel({
    super.key,
    required this.ops,
    required this.store,
    this.members = const <AdminMember>[],
    this.currentMemberId = '',
  });

  final AdminOpsService ops;
  final AdminElevationStore store;
  final List<AdminMember> members;
  final String currentMemberId;

  @override
  State<AdminElevationPanel> createState() => _AdminElevationPanelState();
}

class _AdminElevationPanelState extends State<AdminElevationPanel> {
  static const List<int> _ttlOptions = <int>[10, 20, 30];

  String _purpose = 'diagnostics';
  String _scope = ElevationScopes.diagnostics;
  String _targetMemberId = '';
  String _module = '';
  int _ttl = 30;
  final TextEditingController _reasonCtrl = TextEditingController();
  final TextEditingController _keyCtrl = TextEditingController();
  final TextEditingController _renewKeyCtrl = TextEditingController();
  final TextEditingController _memberInputCtrl = TextEditingController();

  bool _busy = false;
  bool _renewing = false;
  String? _error;
  String? _summaryMd;
  bool _summaryFromServer = true;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_onStoreChanged);
    _syncTicker();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    widget.store.removeListener(_onStoreChanged);
    _reasonCtrl.dispose();
    _keyCtrl.dispose();
    _renewKeyCtrl.dispose();
    _memberInputCtrl.dispose();
    super.dispose();
  }

  void _onStoreChanged() {
    if (!mounted) return;
    setState(() {});
    _syncTicker();
  }

  void _syncTicker() {
    final hasSession = widget.store.session != null;
    if (hasSession && _ticker == null) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        final cleared = widget.store.purgeExpired();
        if (!mounted) return;
        setState(() {});
        if (cleared) {
          _renewing = false;
          _renewKeyCtrl.clear();
          _snack('提权会话已过期，已自动撤销');
        }
        if (widget.store.session == null) {
          _ticker?.cancel();
          _ticker = null;
        }
      });
    } else if (!hasSession && _ticker != null) {
      _ticker?.cancel();
      _ticker = null;
    }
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

  String _messageOf(Object e) {
    if (e is AdminOpsApiException) return e.message;
    final raw = e.toString();
    return raw.startsWith('Exception: ') ? raw.substring(11) : raw;
  }

  /// 服务端 target_scope：预设（all/audit/diagnostics/weekly）直接使用；
  /// member/module 为 UI 伪选项，转换为成员 ID 或模块名。
  String get _targetScope {
    if (_scope == ElevationScopes.member) {
      if (widget.members.isNotEmpty) return _targetMemberId;
      return _memberInputCtrl.text.trim();
    }
    if (_scope == ElevationScopes.module) return _module.trim();
    return _scope;
  }

  Future<void> _start() async {
    if (_busy) return;
    final reason = _reasonCtrl.text.trim();
    final key = _keyCtrl.text.trim();
    final targetScope = _targetScope;
    if (reason.isEmpty) {
      setState(() => _error = '请填写提权原因');
      return;
    }
    if (key.isEmpty) {
      setState(() => _error = '请重新输入 API Key 完成二次校验');
      return;
    }
    if (_scope == ElevationScopes.member && targetScope.isEmpty) {
      setState(() => _error = '请选择或填写目标成员');
      return;
    }
    if (_scope == ElevationScopes.module && targetScope.isEmpty) {
      setState(() => _error = '请填写目标范围（如 audit / audit.backup / sync）');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final session = await widget.ops.startElevation(
        purpose: _purpose,
        targetScope: targetScope.isEmpty ? ElevationScopes.all : targetScope,
        reason: reason,
        confirmApiKey: key,
        ttlMinutes: _ttl,
      );
      _keyCtrl.clear();
      if (!mounted) return;
      widget.store.setSession(session);
      setState(() {
        _busy = false;
        _summaryMd = null;
        _renewing = false;
      });
      _snack('已开启临时提权：${ElevationPurposes.labelOf(_purpose)}');
    } catch (e) {
      _keyCtrl.clear();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _messageOf(e);
      });
    }
  }

  Future<void> _renew() async {
    final session = widget.store.session;
    if (session == null || _busy) return;
    final key = _renewKeyCtrl.text.trim();
    if (key.isEmpty) {
      setState(() => _error = '请重新输入 API Key 完成二次校验');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final updated = await widget.ops.renewElevation(
        session.id,
        confirmApiKey: key,
        ttlMinutes: _ttl,
        current: session,
      );
      _renewKeyCtrl.clear();
      if (!mounted) return;
      widget.store.setSession(updated);
      setState(() {
        _busy = false;
        _renewing = false;
      });
      _snack('已续期 ${updated.ttlMinutes} 分钟');
    } catch (e) {
      _renewKeyCtrl.clear();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _messageOf(e);
      });
    }
  }

  Future<void> _end() async {
    final session = widget.store.session;
    if (session == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await widget.ops.endElevation(session);
      if (!mounted) return;
      widget.store.clear();
      setState(() {
        _busy = false;
        _renewing = false;
        _summaryMd = res.markdown;
        _summaryFromServer = res.fromServer;
      });
      _snack('已结束提权并生成审计摘要');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _messageOf(e);
      });
    }
  }

  Future<void> _revoke() async {
    final session = widget.store.session;
    if (session == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await widget.ops.revokeElevation(session.id);
      if (!mounted) return;
      widget.store.clear();
      setState(() {
        _busy = false;
        _renewing = false;
        if (res.markdown.trim().isNotEmpty) {
          _summaryMd = res.markdown;
          _summaryFromServer = res.fromServer;
        }
      });
      _snack('已立即撤销提权会话');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _messageOf(e);
      });
    }
  }

  String _countdownText(AdminElevationSession s) {
    final remaining = s.remainingAt(widget.store.now());
    final total = remaining.inSeconds;
    final m = total ~/ 60;
    final sec = total % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return '剩余 ${two(m)}:${two(sec)}';
  }

  String _clock(DateTime? t) {
    final l = t?.toLocal();
    if (l == null) return '—';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${l.year}-${two(l.month)}-${two(l.day)} ${two(l.hour)}:${two(l.minute)}:${two(l.second)}';
  }

  String _scopeSummary(AdminElevationSession s) {
    final target = s.targetScope;
    if (ElevationScopes.labels.containsKey(target)) {
      return ElevationScopes.labelOf(target);
    }
    final match = widget.members.where((m) => m.id == target).toList();
    if (match.isNotEmpty) {
      return '指定成员 · ${match.first.name}（$target）';
    }
    return '范围：$target';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final session = widget.store.session;
    return Column(
      key: const ValueKey('elevation_panel'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.verified_user_outlined, size: 20, color: cs.primary),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                '管理员临时提权',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
              ),
            ),
            if (session != null)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: cs.primaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '进行中',
                  key: const ValueKey('elevation-active-badge'),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: cs.onPrimaryContainer,
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          '提权仅扩展诊断与审计接口的临时访问范围，不会展示成员的私人账本、账单或聊天正文；'
          '二次校验的 API Key 不保存、不写日志、不回显（仅作为 confirm_api_key 发送）。',
          key: const ValueKey('elevation-notice'),
          style: TextStyle(fontSize: 12, height: 1.45, color: cs.onSurfaceVariant),
        ),
        const SizedBox(height: 10),
        if (session == null) ..._buildStartForm(cs) else _buildSessionCard(cs, session),
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(
            _error!,
            key: const ValueKey('elevation-error'),
            style: TextStyle(fontSize: 12.5, color: cs.error),
          ),
        ],
        if (_summaryMd != null) ...[
          const SizedBox(height: 12),
          _buildSummary(cs, _summaryMd!),
        ],
      ],
    );
  }

  List<Widget> _buildStartForm(ColorScheme cs) {
    return [
      Text('用途', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
      const SizedBox(height: 4),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final p in ElevationPurposes.all)
            ChoiceChip(
              key: ValueKey('elevation-purpose-$p'),
              label: Text(ElevationPurposes.labelOf(p)),
              selected: _purpose == p,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => setState(() {
                _purpose = p;
                // 默认目标范围与服务端敏感接口 target 对齐：audit→audit / diagnostics→diagnostics / weekly→weekly。
                _scope = ElevationScopes.defaultTargetScopeFor(p);
                _error = null;
              }),
            ),
        ],
      ),
      const SizedBox(height: 8),
      Text('目标范围 target_scope', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
      const SizedBox(height: 4),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final sc in const [
            ElevationScopes.all,
            ElevationScopes.audit,
            ElevationScopes.diagnostics,
            ElevationScopes.weekly,
            ElevationScopes.member,
            ElevationScopes.module,
          ])
            ChoiceChip(
              key: ValueKey('elevation-scope-$sc'),
              label: Text(ElevationScopes.labelOf(sc)),
              selected: _scope == sc,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => setState(() {
                _scope = sc;
                _error = null;
              }),
            ),
        ],
      ),
      if (_scope == ElevationScopes.member) ...[
        const SizedBox(height: 6),
        if (widget.members.isNotEmpty)
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final m in widget.members)
                ChoiceChip(
                  key: ValueKey('elevation-member-${m.id}'),
                  label: Text(m.name.isEmpty ? m.id : m.name),
                  selected: _targetMemberId == m.id,
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) => setState(() {
                    _targetMemberId = m.id;
                    _error = null;
                  }),
                ),
            ],
          )
        else
          TextField(
            key: const ValueKey('elevation-member-input'),
            controller: _memberInputCtrl,
            decoration: const InputDecoration(
              labelText: '目标成员 ID',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
      ],
      if (_scope == ElevationScopes.module) ...[
        const SizedBox(height: 6),
        TextField(
          key: const ValueKey('elevation-module-input'),
          onChanged: (v) => _module = v,
          decoration: const InputDecoration(
            labelText: '目标范围（如 audit / audit.backup / diagnostics / weekly / sync）',
            isDense: true,
            border: OutlineInputBorder(),
          ),
        ),
      ],
      const SizedBox(height: 8),
      TextField(
        key: const ValueKey('elevation-reason-input'),
        controller: _reasonCtrl,
        maxLength: 120,
        onChanged: (_) => setState(() => _error = null),
        decoration: const InputDecoration(
          labelText: '提权原因（必填，写入审计）',
          counterText: '',
          isDense: true,
          border: OutlineInputBorder(),
        ),
      ),
      const SizedBox(height: 8),
      Text('有效期（默认 30 分钟，最长 30 分钟）', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
      const SizedBox(height: 4),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final ttl in _ttlOptions)
            ChoiceChip(
              key: ValueKey('elevation-ttl-$ttl'),
              label: Text('$ttl 分钟'),
              selected: _ttl == ttl,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => setState(() => _ttl = ttl),
            ),
        ],
      ),
      const SizedBox(height: 8),
      TextField(
        key: const ValueKey('elevation-key-input'),
        controller: _keyCtrl,
        obscureText: true,
        enableSuggestions: false,
        autocorrect: false,
        keyboardType: TextInputType.visiblePassword,
        autofillHints: const <String>[],
        decoration: const InputDecoration(
          labelText: '二次校验：重新输入 API Key',
          helperText: '仅随本次请求发送为 confirm_api_key，不保存、不写日志',
          isDense: true,
          border: OutlineInputBorder(),
        ),
      ),
      const SizedBox(height: 10),
      FilledButton.icon(
        key: const ValueKey('elevation-start'),
        onPressed: _busy ? null : _start,
        icon: _busy
            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.lock_open_rounded, size: 18),
        label: Text(_busy ? '正在校验…' : '开始提权会话'),
      ),
    ];
  }

  Widget _buildSessionCard(ColorScheme cs, AdminElevationSession session) {
    return Container(
      key: const ValueKey('elevation-session-card'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${ElevationPurposes.labelOf(session.purpose)} · ${_scopeSummary(session)}',
            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          Text(
            '原因：${session.reason.isEmpty ? '—' : session.reason}',
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          Text(
            '到期：${_clock(session.expiresAt)}（TTL ${session.ttlMinutes} 分钟）',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          Text(
            _countdownText(session),
            key: const ValueKey('elevation-countdown'),
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('elevation-renew'),
                onPressed: _busy ? null : () => setState(() {
                  _renewing = !_renewing;
                  _error = null;
                }),
                icon: const Icon(Icons.autorenew_rounded, size: 16),
                label: const Text('续期'),
              ),
              OutlinedButton.icon(
                key: const ValueKey('elevation-end'),
                onPressed: _busy ? null : _end,
                icon: const Icon(Icons.stop_circle_outlined, size: 16),
                label: const Text('结束并生成摘要'),
              ),
              TextButton.icon(
                key: const ValueKey('elevation-revoke'),
                onPressed: _busy ? null : _revoke,
                style: TextButton.styleFrom(foregroundColor: cs.error),
                icon: const Icon(Icons.block_rounded, size: 16),
                label: const Text('立即撤销'),
              ),
            ],
          ),
          if (_renewing) ...[
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('elevation-renew-key-input'),
              controller: _renewKeyCtrl,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              keyboardType: TextInputType.visiblePassword,
              autofillHints: const <String>[],
              decoration: const InputDecoration(
                labelText: '续期二次校验：重新输入 API Key',
                isDense: true,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 6),
            FilledButton.icon(
              key: const ValueKey('elevation-renew-confirm'),
              onPressed: _busy ? null : _renew,
              icon: const Icon(Icons.check_rounded, size: 16),
              label: const Text('确认续期'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSummary(ColorScheme cs, String markdown) {
    return Container(
      key: const ValueKey('elevation-summary'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  '审计摘要（脱敏 Markdown）',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                ),
              ),
              TextButton.icon(
                key: const ValueKey('elevation-summary-copy'),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: markdown));
                  _snack('已复制审计摘要');
                },
                icon: const Icon(Icons.copy_rounded, size: 16),
                label: const Text('复制'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SelectableText(
            markdown,
            key: const ValueKey('elevation-summary-text'),
            style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5, height: 1.45),
          ),
          const SizedBox(height: 4),
          Text(
            _summaryFromServer ? '由服务端生成（脱敏）' : '服务端未返回摘要，已由客户端按会话元数据生成',
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}
