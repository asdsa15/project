// v1.6 §13.5 家庭意见箱（客户端）：故障 / 想法 / 好用 / 希望更方便。
//
// - 成员：提交意见（POST /api/feedback，strict 白名单 category/text/page/action/app_version）+
//   查看自己提交的内容与审阅状态（服务端按 owner_id 过滤，客户端再做一次归属过滤）；
// - 管理员：GET /api/feedback?all=1 查看全部（按分类/状态服务端筛选，按成员客户端筛选），
//   标记 已审阅(triaged) / 已完成(done) / 不处理(wontfix)：PATCH /api/feedback/:id 仅发送 {status}；
// - 服务端不提供审阅说明/私人备注字段，界面不再发送或展示备注。
// - 不发送任何 API Key、原始 URL、聊天或账单正文。
import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/admin_ops_service.dart';
import '../../services/admin_service.dart' show formatAdminTime;
import '../../services/app_state.dart';
import '../../services/feedback_service.dart';
import '../../utils/app_version.dart';
import '../settings/settings_ui.dart';

class FamilyFeedbackInboxPage extends StatefulWidget {
  const FamilyFeedbackInboxPage({
    super.key,
    required this.state,
    this.ops,
  });

  final AppState state;
  final AdminOpsService? ops;

  @override
  State<FamilyFeedbackInboxPage> createState() => _FamilyFeedbackInboxPageState();
}

class _FamilyFeedbackInboxPageState extends State<FamilyFeedbackInboxPage> {
  late final AdminOpsService _ops;
  late final bool _ownsOps;

  bool _loading = true;
  String? _error;
  String? _submitError;
  bool _submitting = false;
  List<FamilyFeedbackItem> _items = const <FamilyFeedbackItem>[];
  String _ownerFilter = '';
  String _categoryFilter = '';
  String _statusFilter = '';

  bool get _isAdmin => widget.state.isAdmin;
  String get _myId => (widget.state.currentMember?['id'] ?? '').toString().trim();

  @override
  void initState() {
    super.initState();
    _ops = widget.ops ?? AdminOpsService();
    _ownsOps = widget.ops == null;
    unawaited(_load());
  }

  @override
  void dispose() {
    if (_ownsOps) _ops.close();
    super.dispose();
  }

  String _messageOf(Object e) {
    if (e is AdminOpsApiException) return e.message;
    final raw = e.toString();
    return raw.startsWith('Exception: ') ? raw.substring(11) : raw;
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  bool _matchesLocal(FamilyFeedbackItem item) {
    if (!_isAdmin) {
      if (item.ownerId.isNotEmpty && _myId.isNotEmpty && item.ownerId != _myId) {
        return false;
      }
    } else if (_ownerFilter.isNotEmpty && item.ownerId != _ownerFilter) {
      return false;
    }
    if (_categoryFilter.isNotEmpty && item.category != _categoryFilter) return false;
    if (_statusFilter.isNotEmpty && item.statusCode != _statusFilter) return false;
    return true;
  }

  List<FamilyFeedbackItem> get _visibleItems =>
      _items.where(_matchesLocal).toList(growable: false);

  List<({String id, String label})> get _ownerChoices {
    final seen = <String, String>{};
    for (final it in _items) {
      if (it.ownerId.isEmpty) continue;
      final name = it.ownerName.isEmpty ? it.ownerId : it.ownerName;
      seen.putIfAbsent(it.ownerId, () => name);
    }
    return <({String id, String label})>[
      for (final e in seen.entries) (id: e.key, label: e.value),
    ];
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await _ops.listFamilyFeedback(
        category: _categoryFilter.isEmpty ? null : _categoryFilter,
        status: _statusFilter.isEmpty ? null : _statusFilter,
        all: _isAdmin,
      );
      if (!mounted) return;
      setState(() {
        _items = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _messageOf(e);
      });
    }
  }

  Future<void> _newFeedback() async {
    if (_submitting) return;
    final draft = await showDialog<({String category, String text})>(
      context: context,
      builder: (_) => const _NewFamilyFeedbackDialog(),
    );
    if (draft == null || !mounted) return;
    await _submit(draft.category, draft.text);
  }

  Future<void> _submit(String category, String text) async {
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    final cleanText = redactSensitiveText(text.trim(), maxLength: 2000);
    try {
      final item = await _ops.submitFamilyFeedback(
        category: category,
        text: cleanText,
        page: '家庭意见箱',
        action: 'submit',
        appVersion: kAppVersion,
      );
      if (!mounted) return;
      setState(() {
        _submitting = false;
        if (item.id.isNotEmpty || item.text.isNotEmpty) {
          _items = <FamilyFeedbackItem>[
            item,
            ..._items.where((x) => x.id != item.id || item.id.isEmpty),
          ];
        }
      });
      _snack('已提交到家庭意见箱（待管理员审阅）');
      unawaited(_load());
    } catch (e) {
      if (!mounted) return;
      final msg = _messageOf(e);
      final offline = widget.state.isConfigured == false || (e is AdminOpsApiException && e.statusCode == 0);
      setState(() {
        _submitting = false;
        _submitError = offline
            ? '未发送：$msg（不会自动重试；请在「意见反馈与报障」复制或导出本机反馈）'
            : '未发送：$msg';
      });
      _snack('未发送到家庭意见箱：$msg');
    }
  }

  Future<void> _updateStatus(FamilyFeedbackItem item, String statusCode) async {
    if (item.id.isEmpty) return;
    try {
      final updated = await _ops.updateFamilyFeedback(item.id, status: statusCode);
      if (!mounted) return;
      setState(() {
        _items = <FamilyFeedbackItem>[
          for (final x in _items)
            if (x.id == item.id) (updated ?? x.copyWith(status: statusCode)) else x,
        ];
      });
      _snack('已标记为「${FamilyFeedbackStatuses.labelOf(statusCode)}」');
    } catch (e) {
      if (!mounted) return;
      _snack(_messageOf(e));
    }
  }

  Widget _buildItem(ColorScheme cs, FamilyFeedbackItem item) {
    final statusCode = item.statusCode;
    return Container(
      key: ValueKey('inbox-item-${item.id}'),
      margin: const EdgeInsets.only(bottom: 10),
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
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: cs.primaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  item.categoryLabel,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: cs.onPrimaryContainer,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _isAdmin
                      ? '来自：${item.ownerName.isNotEmpty ? item.ownerName : (item.ownerId.isEmpty ? '未知成员' : item.ownerId)}'
                      : '我提交的',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  item.statusLabel,
                  key: ValueKey('inbox-status-${item.id}'),
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(item.text, style: const TextStyle(fontSize: 13, height: 1.45)),
          const SizedBox(height: 4),
          Text(
            [
              if (item.createdAt.isNotEmpty) formatAdminTime(item.createdAt),
              if (item.page.isNotEmpty) item.page,
              if (item.action.isNotEmpty) item.action,
              if (item.appVersion.isNotEmpty) 'v${item.appVersion}',
            ].join(' · '),
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
          if (_isAdmin) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                OutlinedButton(
                  key: ValueKey('inbox-mark-reviewed-${item.id}'),
                  style: _compactStyle,
                  onPressed: statusCode == FamilyFeedbackStatuses.triaged
                      ? null
                      : () => _updateStatus(item, FamilyFeedbackStatuses.triaged),
                  child: const Text('已审阅'),
                ),
                OutlinedButton(
                  key: ValueKey('inbox-mark-done-${item.id}'),
                  style: _compactStyle,
                  onPressed: statusCode == FamilyFeedbackStatuses.done
                      ? null
                      : () => _updateStatus(item, FamilyFeedbackStatuses.done),
                  child: const Text('已完成'),
                ),
                OutlinedButton(
                  key: ValueKey('inbox-mark-rejected-${item.id}'),
                  style: _compactStyle,
                  onPressed: statusCode == FamilyFeedbackStatuses.wontfix
                      ? null
                      : () => _updateStatus(item, FamilyFeedbackStatuses.wontfix),
                  child: const Text('不处理'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  static final ButtonStyle _compactStyle = OutlinedButton.styleFrom(
    visualDensity: VisualDensity.compact,
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
    minimumSize: const Size(0, 32),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final visible = _visibleItems;
    final owners = _ownerChoices;
    return SettingsScaffold(
      title: '家庭意见箱',
      bodyKey: const ValueKey('family_feedback_inbox_page'),
      children: [
        SettingsCard(
          padding: const EdgeInsets.all(12),
          children: [
            Row(
              children: [
                Icon(Icons.inbox_outlined, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                const Expanded(
                  child: Text(
                    '故障 · 想法 · 好用 · 希望更方便',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  key: const ValueKey('inbox-refresh'),
                  tooltip: '刷新',
                  visualDensity: VisualDensity.compact,
                  onPressed: _loading ? null : _load,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _isAdmin
                  ? '管理员可见全部成员的意见与状态（服务端按 all=1 返回）；可标记已审阅 / 已完成 / 不处理。'
                  : '成员只能看到自己提交的内容与审阅状态（服务端按当前成员过滤，不会返回其他成员的意见）。',
              key: const ValueKey('inbox-privacy-note'),
              style: TextStyle(fontSize: 12, height: 1.45, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const ValueKey('inbox-new'),
              onPressed: _submitting ? null : _newFeedback,
              icon: _submitting
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.add_comment_outlined, size: 18),
              label: const Text('提交意见'),
            ),
            if (_submitError != null) ...[
              const SizedBox(height: 6),
              Text(
                _submitError!,
                key: const ValueKey('inbox-submit-error'),
                style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.error),
              ),
            ],
          ],
        ),
        if (_isAdmin) ...[
          SettingsSectionLabel('筛选（管理员）'),
          SettingsCard(
            padding: const EdgeInsets.all(12),
            children: [
              Row(
                children: [
                  Text('成员', style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: DropdownButton<String>(
                      key: const ValueKey('inbox-filter-owner'),
                      isDense: true,
                      isExpanded: true,
                      value: _ownerFilter,
                      items: <DropdownMenuItem<String>>[
                        const DropdownMenuItem<String>(value: '', child: Text('全部成员')),
                        for (final o in owners)
                          DropdownMenuItem<String>(value: o.id, child: Text(o.label)),
                      ],
                      onChanged: (v) {
                        setState(() => _ownerFilter = v ?? '');
                        unawaited(_load());
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  ChoiceChip(
                    key: const ValueKey('inbox-filter-category-all'),
                    label: const Text('全部分类'),
                    selected: _categoryFilter.isEmpty,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) {
                      setState(() => _categoryFilter = '');
                      unawaited(_load());
                    },
                  ),
                  for (final c in FamilyFeedbackCategories.all)
                    ChoiceChip(
                      key: ValueKey('inbox-filter-category-$c'),
                      label: Text(FamilyFeedbackCategories.labelOf(c)),
                      selected: _categoryFilter == c,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) {
                        setState(() => _categoryFilter = c);
                        unawaited(_load());
                      },
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  ChoiceChip(
                    key: const ValueKey('inbox-filter-status-all'),
                    label: const Text('全部状态'),
                    selected: _statusFilter.isEmpty,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) {
                      setState(() => _statusFilter = '');
                      unawaited(_load());
                    },
                  ),
                  for (final s in FamilyFeedbackStatuses.all)
                    ChoiceChip(
                      key: ValueKey('inbox-filter-status-$s'),
                      label: Text(FamilyFeedbackStatuses.labelOf(s)),
                      selected: _statusFilter == s,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) {
                        setState(() => _statusFilter = s);
                        unawaited(_load());
                      },
                    ),
                ],
              ),
            ],
          ),
        ],
        SettingsSectionLabel(_isAdmin ? '全部意见' : '我提交的意见'),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 20),
            child: Center(child: CircularProgressIndicator(key: ValueKey('inbox-loading'))),
          )
        else if (_error != null)
          SettingsCard(
            padding: const EdgeInsets.all(12),
            children: [
              Text(
                '意见箱加载失败：$_error',
                key: const ValueKey('inbox-error'),
                style: TextStyle(fontSize: 12.5, color: cs.error),
              ),
              const SizedBox(height: 6),
              OutlinedButton(
                key: const ValueKey('inbox-retry'),
                onPressed: _load,
                child: const Text('重试'),
              ),
            ],
          )
        else if (visible.isEmpty)
          SettingsCard(
            padding: const EdgeInsets.all(12),
            children: [
              Text(
                _isAdmin ? '暂无家庭成员意见' : '你还没有提交过意见，点「提交意见」开始',
                key: const ValueKey('inbox-empty'),
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ],
          )
        else
          for (final item in visible) _buildItem(cs, item),
        const SizedBox(height: 6),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 4),
          child: SettingsNote(
            '意见箱只发送分类、正文与页面/动作/版本等白名单字段；不发送 API Key、原始 URL、'
            '聊天正文或账单明细。离线时提交不会自动重试，可在意见反馈页复制/导出本机副本。',
          ),
        ),
      ],
    );
  }
}

class _NewFamilyFeedbackDialog extends StatefulWidget {
  const _NewFamilyFeedbackDialog();

  @override
  State<_NewFamilyFeedbackDialog> createState() => _NewFamilyFeedbackDialogState();
}

class _NewFamilyFeedbackDialogState extends State<_NewFamilyFeedbackDialog> {
  final TextEditingController _text = TextEditingController();
  String _category = FamilyFeedbackCategories.fault;
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _text.text.trim();
    if (text.isEmpty) {
      setState(() => _error = '请填写意见内容');
      return;
    }
    Navigator.of(context).pop((category: _category, text: text));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      key: const ValueKey('inbox-new-dialog'),
      title: const Text('提交到家庭意见箱'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('分类', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final c in FamilyFeedbackCategories.all)
                  ChoiceChip(
                    key: ValueKey('inbox-cat-$c'),
                    label: Text(FamilyFeedbackCategories.labelOf(c)),
                    selected: _category == c,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => setState(() {
                      _category = c;
                      _error = null;
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('inbox-text-input'),
              controller: _text,
              minLines: 3,
              maxLines: 5,
              maxLength: 1000,
              onChanged: (_) => setState(() => _error = null),
              decoration: InputDecoration(
                hintText: '例如：希望快递取件码更方便查看；或某个操作卡住了…',
                border: const OutlineInputBorder(),
                isDense: true,
                errorText: _error,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '将发送给家庭管理员：分类、正文与页面/动作/版本；不包含 API Key、URL 或账单明细。',
              style: TextStyle(fontSize: 11.5, height: 1.4, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('inbox-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('inbox-submit'),
          onPressed: _submit,
          child: const Text('发送'),
        ),
      ],
    );
  }
}
