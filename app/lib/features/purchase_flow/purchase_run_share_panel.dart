// 采购清单 owner 的「家人共享」入口。
//
// 只有 owner 打开展示页时才会出现（GET run 本身仅 owner 可读）。
// 共享/撤销都只在用户明确点击「共享给家人 / 指定成员 / 撤销」后才发请求：
//   * 初次只读 GET .../shares，绝不自动授予；
//   * 家庭视图默认私有，未授予时其他成员读不到；
//   * 撤销即时生效，下一次家庭视图读取就会拒绝。

import 'package:flutter/material.dart';

import '../../services/admin_ops_service.dart'
    show formatFeatureDisabledMessage;
import '../../services/app_state.dart';
import 'purchase_flow_repository.dart' show PurchaseFlowFailure;
import 'purchase_run_share_api.dart';

class PurchaseRunSharePanel extends StatefulWidget {
  const PurchaseRunSharePanel({
    super.key,
    required this.state,
    required this.runId,
    this.api,
  });

  final AppState state;
  final String runId;

  /// 仅测试注入；缺省用 [PurchaseRunShareApi]。
  final PurchaseRunShareApi? api;

  @override
  State<PurchaseRunSharePanel> createState() => _PurchaseRunSharePanelState();
}

class _PurchaseRunSharePanelState extends State<PurchaseRunSharePanel> {
  late PurchaseRunShareApi _api;
  List<PurchaseRunShare> _shares = const <PurchaseRunShare>[];
  bool _loading = true;
  bool _busy = false;
  bool _hasConfirmedSnapshot = false;
  DateTime? _lastConfirmedAt;
  String? _error;
  String? _notice;
  int _reqSeq = 0;
  String _accountFp = '';

  String get _runId => widget.runId.trim();

  String _currentAccountFp() {
    final mid = (widget.state.currentMember?['id'] ?? '').toString().trim();
    return '${widget.state.serverUrl.trim()}|${widget.state.accountScopeKey}|$mid';
  }

  @override
  void initState() {
    super.initState();
    _api = widget.api ?? PurchaseRunShareApi(widget.state);
    _accountFp = _currentAccountFp();
    widget.state.addListener(_onStateChanged);
    _loadShares();
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    final nextFp = _currentAccountFp();
    if (nextFp == _accountFp) return;
    _accountFp = nextFp;
    _reqSeq++;
    if (!mounted) return;
    setState(() {
      _shares = const <PurchaseRunShare>[];
      _hasConfirmedSnapshot = false;
      _lastConfirmedAt = null;
      _error = null;
      _notice = null;
    });
    _loadShares();
  }

  @override
  void didUpdateWidget(covariant PurchaseRunSharePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_onStateChanged);
      widget.state.addListener(_onStateChanged);
      _accountFp = _currentAccountFp();
    }
    if (oldWidget.api != widget.api) {
      _api = widget.api ?? PurchaseRunShareApi(widget.state);
    }
    if (oldWidget.runId != widget.runId) {
      _reqSeq++;
      _shares = const <PurchaseRunShare>[];
      _hasConfirmedSnapshot = false;
      _lastConfirmedAt = null;
      _error = null;
      _notice = null;
      _loadShares();
    }
  }

  String _failureText(Object e) {
    if (e is PurchaseFlowFailure) {
      if (e.statusCode == 403 && e.code == 'feature_disabled') {
        return formatFeatureDisabledMessage(
          'purchase_flow.write',
          isAdmin: widget.state.isAdmin,
          retainedHint: '已有共享仍可查看或撤销',
          fallbackHint: '可继续查看或撤销已有共享，如需新增共享请联系管理员开启',
        );
      }
      return e.message;
    }
    return '共享操作没有完成：$e';
  }

  Future<void> _loadShares() async {
    if (_runId.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    final seq = ++_reqSeq;
    final runId = _runId;
    final fp = _accountFp;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await _api.listShares(runId);
      if (!mounted || seq != _reqSeq || runId != _runId || fp != _accountFp) {
        return;
      }
      setState(() {
        _shares = result.shares;
        _hasConfirmedSnapshot = true;
        _lastConfirmedAt = DateTime.now();
        _loading = false;
      });
    } catch (e) {
      if (!mounted || seq != _reqSeq || runId != _runId || fp != _accountFp) {
        return;
      }
      setState(() {
        _loading = false;
        _error = _failureText(e);
      });
    }
  }

  Future<void> _runBusy(
    Future<PurchaseRunShareResult> Function() action, {
    required String Function(PurchaseRunShareResult result) notice,
  }) async {
    if (_busy || _runId.isEmpty) return;
    final seq = ++_reqSeq;
    final runId = _runId;
    final fp = _accountFp;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      final result = await action();
      if (!mounted || seq != _reqSeq || runId != _runId || fp != _accountFp) {
        return;
      }
      setState(() {
        _busy = false;
        _shares = result.shares;
        _hasConfirmedSnapshot = true;
        _lastConfirmedAt = DateTime.now();
        _notice = notice(result);
      });
    } catch (e) {
      if (!mounted || seq != _reqSeq || runId != _runId || fp != _accountFp) {
        return;
      }
      setState(() {
        _busy = false;
        _error = _failureText(e);
      });
    }
  }

  Future<void> _shareWithFamily() {
    return _runBusy(
      () => _api.shareWithFamily(_runId),
      notice: (_) => '已共享给家人：家庭视图现在可以查看这份清单（仅标题、数量、状态）。',
    );
  }

  Future<void> _shareWithMembers() async {
    if (_busy || _runId.isEmpty) return;
    final others = _otherMembers();
    if (others.isEmpty) {
      setState(() {
        _error = '还没有其他家庭成员可指定。';
        _notice = null;
      });
      return;
    }
    final picked = await showDialog<Set<String>>(
      context: context,
      builder: (ctx) => _MemberPickerDialog(members: others),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    await _runBusy(
      () => _api.shareWithMembers(_runId, picked.toList(growable: false)),
      notice: (_) => '已共享给 ${picked.length} 位成员。',
    );
  }

  Future<void> _revokeAll() {
    return _runBusy(
      () => _api.revokeShares(_runId, all: true),
      notice: (r) => r.revokedCount > 0
          ? '已撤销共享，其他成员不能再查看这份清单。'
          : '当前没有生效中的共享。',
    );
  }

  List<Map<String, dynamic>> _otherMembers() {
    final me = (widget.state.currentMember?['id'] ?? '').toString().trim();
    final out = <Map<String, dynamic>>[];
    for (final raw in widget.state.familyMembers) {
      final id = (raw['id'] ?? '').toString().trim();
      if (id.isEmpty || id == me) continue;
      out.add(raw);
    }
    return out;
  }

  String _memberName(String id) {
    for (final raw in widget.state.familyMembers) {
      if ((raw['id'] ?? '').toString().trim() == id) {
        final name = (raw['name'] ?? raw['nickname'] ?? '').toString().trim();
        if (name.isNotEmpty) return name;
      }
    }
    return id;
  }

  String _shareLabel(PurchaseRunShare share) {
    if (share.isFamily) return '家人可见';
    if (share.isMember) {
      final vid = share.viewerId ?? '';
      return '指定成员：${_memberName(vid)}';
    }
    return share.scope;
  }

  String _formatConfirmTime(DateTime t) {
    final l = t.toLocal();
    final hh = l.hour.toString().padLeft(2, '0');
    final mm = l.minute.toString().padLeft(2, '0');
    final ss = l.second.toString().padLeft(2, '0');
    return '$hh:$mm:$ss';
  }

  String _activeSummary(List<PurchaseRunShare> active) {
    if (!_hasConfirmedSnapshot) {
      return '未能确认共享范围 · 请点重试';
    }
    final base = active.isEmpty
        ? '尚未共享给其他成员'
        : '已共享：${active.map(_shareLabel).join('、')}';
    if ((_error ?? '').trim().isNotEmpty && _lastConfirmedAt != null) {
      return '$base（上次确认 ${_formatConfirmTime(_lastConfirmedAt!)}）';
    }
    return base;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final active = _shares.where((s) => s.active).toList(growable: false);
    final others = _otherMembers();
    return Card(
      key: const ValueKey<String>('run-share-card'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.people_outline, size: 20, color: theme.colorScheme.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '家人共享',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (_loading)
                  Text('正在读取共享状态…', style: theme.textTheme.bodySmall)
                else
                  TextButton(
                    key: const ValueKey<String>('run-share-refresh'),
                    onPressed: _busy ? null : _loadShares,
                    child: const Text('刷新'),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '默认只有你自己能看这份采购清单。只有你明确点下面的按钮，家人才会在「家庭视图」里看到脱敏结果（只有标题、数量、状态，不含价格、支付方式、账单或认领人）。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            if ((_notice ?? '').trim().isNotEmpty) ...<Widget>[
              Container(
                key: const ValueKey<String>('run-share-notice'),
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(_notice!.trim(), style: theme.textTheme.bodySmall),
              ),
              const SizedBox(height: 8),
            ],
            if ((_error ?? '').trim().isNotEmpty) ...<Widget>[
              Container(
                key: const ValueKey<String>('run-share-error'),
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.error.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  _error!.trim(),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
            if (!_loading) ...<Widget>[
              Text(
                _activeSummary(active),
                key: const ValueKey<String>('run-share-active-summary'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: active.isEmpty ? FontWeight.w400 : FontWeight.w600,
                ),
              ),
              if (active.isNotEmpty) ...<Widget>[
                const SizedBox(height: 6),
                for (final share in active)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            _shareLabel(share),
                            style: theme.textTheme.bodySmall,
                          ),
                        ),
                        if (share.shareId.isNotEmpty)
                          TextButton(
                            key: ValueKey<String>('revoke-share-${share.shareId}'),
                            onPressed: _busy
                                ? null
                                : () => _runBusy(
                                    () => _api.revokeShares(
                                      _runId,
                                      shareId: share.shareId,
                                    ),
                                    notice: (_) => '已撤销该成员的共享。',
                                  ),
                            child: const Text('撤销'),
                          ),
                      ],
                    ),
                  ),
              ],
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  FilledButton.tonal(
                    key: const ValueKey<String>('share-with-family'),
                    onPressed: _busy ? null : _shareWithFamily,
                    child: const Text('共享给家人'),
                  ),
                  OutlinedButton(
                    key: const ValueKey<String>('share-with-member'),
                    onPressed: _busy || others.isEmpty ? null : _shareWithMembers,
                    child: const Text('指定成员'),
                  ),
                  if (active.isNotEmpty)
                    TextButton(
                      key: const ValueKey<String>('revoke-all-shares'),
                      onPressed: _busy ? null : _revokeAll,
                      child: const Text('撤销全部共享'),
                    ),
                ],
              ),
              if (others.isEmpty) ...<Widget>[
                const SizedBox(height: 4),
                Text(
                  '还没有其他家庭成员可指定。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _MemberPickerDialog extends StatefulWidget {
  const _MemberPickerDialog({required this.members});

  final List<Map<String, dynamic>> members;

  @override
  State<_MemberPickerDialog> createState() => _MemberPickerDialogState();
}

class _MemberPickerDialogState extends State<_MemberPickerDialog> {
  final Set<String> _selected = <String>{};

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('共享给指定成员'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (final m in widget.members)
              CheckboxListTile(
                key: ValueKey<String>('share-member-${m['id']}'),
                value: _selected.contains('${m['id']}'),
                onChanged: (checked) {
                  setState(() {
                    if (checked == true) {
                      _selected.add('${m['id']}');
                    } else {
                      _selected.remove('${m['id']}');
                    }
                  });
                },
                title: Text(
                  (() {
                    final name = (m['name'] ?? m['nickname'] ?? '').toString().trim();
                    return name.isEmpty ? '${m['id']}' : name;
                  })(),
                ),
                subtitle: Text('只能看到标题、数量、状态，看不到价格与支付信息。'),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
              ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey<String>('share-members-confirm'),
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.of(context).pop(Set<String>.from(_selected)),
          child: const Text('共享'),
        ),
      ],
    );
  }
}
