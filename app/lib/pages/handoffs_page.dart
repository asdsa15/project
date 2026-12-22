import 'package:flutter/material.dart';

import '../services/api_client.dart';
import '../services/app_state.dart';
import '../theme/tokens.dart';

/// 家庭任务交接（v1.7）：待接手 / 已接手 / 已完成 / 已拒绝 / 已撤回。
///
/// 无参即可构造（`const HandoffsPage()`）；测试或嵌入时可注入 [state] / [client]。
class HandoffsPage extends StatefulWidget {
  final AppState? state;
  final LifeOsApiClient? client;

  const HandoffsPage({super.key, this.state, this.client});

  @override
  State<HandoffsPage> createState() => _HandoffsPageState();
}

const List<String> _kHandoffStatusOrder = <String>[
  'offered',
  'accepted',
  'completed',
  'declined',
  'withdrawn',
];

String _s(dynamic v) => v == null ? '' : v.toString().trim();

String _ymd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

DateTime? _parseDay(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return null;
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(s);
  if (m != null) {
    return DateTime.tryParse('${m.group(1)}-${m.group(2)}-${m.group(3)}');
  }
  final parsed = DateTime.tryParse(s);
  return parsed == null ? null : DateTime(parsed.year, parsed.month, parsed.day);
}

/// 截止日期相对今天：正数表示已逾期天数，0 今天，1 明天，-1 其他未来。
int _dueOffsetDays(DateTime? due) {
  if (due == null) return -1;
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  return today.difference(due).inDays;
}

String _sourceLabel(String sourceType) {
  switch (sourceType) {
    case 'todo':
      return '待办任务';
    case 'manual':
    case '':
      return '手动发起';
    case 'bill':
      return '账单';
    case 'subscription':
      return '订阅';
    case 'event':
      return '日程';
    case 'homework':
      return '作业';
    default:
      return sourceType;
  }
}

/// 服务端错误 → 展示文案（优先服务端 message；message 为空/等于错误码时用兜底）。
String _handoffErrorText(ApiException e) {
  final code = e.code ?? '';
  final msg = e.message.trim();
  if (code == 'duplicate') return '该任务已存在待处理的交接';
  if (code == 'version_conflict') return '已被他人更新，已刷新最新状态';
  if (code == 'invalid_transition' && (msg.isEmpty || msg == code)) {
    return '当前交接状态不允许此操作';
  }
  if (code == 'not_found' && (msg.isEmpty || msg == code)) {
    return '交接不存在或已被删除';
  }
  if (msg.isNotEmpty && msg != code) return msg;
  switch (code) {
    case 'forbidden':
      return '无权执行此操作';
    case 'invalid_body':
      return '提交内容不合法，请检查后重试';
    case 'too_many_requests':
      return '操作过于频繁，请稍后再试';
    default:
      return '操作失败（${e.statusCode}），请稍后重试';
  }
}

class _HandoffsPageState extends State<HandoffsPage> {
  AppState? _state;
  late LifeOsApiClient _client;
  final Set<String> _busy = <String>{};
  String _filter = 'all';
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    _bind();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refresh();
    });
  }

  void _bind() {
    _state = widget.state ?? AppState.activeInstance;
    _client =
        widget.client ??
        _state?.client ??
        LifeOsApiClient(baseUrl: '', apiKey: '');
  }

  Future<void> _refresh() async {
    final s = _state;
    if (s == null || !s.isConfigured || _refreshing) return;
    _refreshing = true;
    try {
      await s.syncResource('task-handoffs');
    } finally {
      _refreshing = false;
    }
  }

  String _me() => _s(_state?.currentMember?['id']);

  String _assignerId(Map<String, dynamic> row) =>
      _s(row['assigner_id'] ?? row['owner_id']);

  String _memberName(String id, [String? fallback]) {
    if (id.isEmpty) return '—';
    final members = _state?.familyMembers ?? const <Map<String, dynamic>>[];
    for (final m in members) {
      if (_s(m['id']) == id) {
        final n = _s(m['name']);
        if (n.isNotEmpty) return n;
      }
    }
    final cur = _state?.currentMember;
    if (cur != null && _s(cur['id']) == id) {
      final n = _s(cur['name']);
      if (n.isNotEmpty) return n;
    }
    final fb = (fallback ?? '').trim();
    if (fb.isNotEmpty) return fb;
    return id;
  }

  String _assignerName(Map<String, dynamic> row) =>
      _memberName(_assignerId(row), _s(row['assigner_name']));

  String _assigneeName(Map<String, dynamic> row) =>
      _memberName(_s(row['assignee_id']), _s(row['assignee_name']));

  Future<void> _respond(Map<String, dynamic> row, String action) async {
    final id = _s(row['id']);
    if (id.isEmpty || _busy.contains(id)) return;
    final version =
        (row['version'] is num)
            ? (row['version'] as num).toInt()
            : int.tryParse(_s(row['version'])) ?? 1;
    final state = _state;
    setState(() => _busy.add(id));
    String message;
    try {
      await _client.respondTaskHandoff(id, action, version);
      message = switch (action) {
        'accept' => '已接受交接',
        'decline' => '已拒绝交接',
        'withdraw' => '已撤回交接',
        'complete' => '交接已完成',
        _ => '操作成功',
      };
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
      await state?.syncResource('task-handoffs');
    } on ApiException catch (e) {
      if (e.statusCode == 409) {
        message = (e.code == 'version_conflict' || (e.code ?? '').isEmpty)
            ? '已被他人更新，已刷新最新状态'
            : _handoffErrorText(e);
      } else {
        message = _handoffErrorText(e);
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
      if (e.statusCode == 409) {
        await state?.syncResource('task-handoffs');
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('操作失败，请稍后重试')),
      );
    } finally {
      if (mounted) setState(() => _busy.remove(id));
    }
  }

  Future<void> _openCreate() async {
    final state = _state;
    final me = _me();
    final members = (state?.familyMembers ?? const <Map<String, dynamic>>[])
        .where((m) => _s(m['id']).isNotEmpty && _s(m['id']) != me)
        .toList();
    final todos = (state?.todos ?? const <Map<String, dynamic>>[])
        .where((t) {
          if (_s(t['deleted_at']).isNotEmpty) return false;
          final v = t['is_completed'];
          if (v is bool) return !v;
          if (v is num) return v == 0;
          final s = _s(v).toLowerCase();
          return s != '1' && s != 'true';
        })
        .toList();
    final messenger = ScaffoldMessenger.of(context);
    final created = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _CreateHandoffSheet(
        client: _client,
        members: members,
        todos: todos,
        currentId: me,
      ),
    );
    if (created == true && mounted) {
      messenger.showSnackBar(const SnackBar(content: Text('已发起交接')));
      await state?.syncResource('task-handoffs');
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    if (state == null) return _buildScaffold(context, const []);
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) => _buildScaffold(context, state.taskHandoffs),
    );
  }

  List<Map<String, dynamic>> _prepareRows(List<Map<String, dynamic>> raw) {
    final me = _me();
    final rows = raw
        .where((r) => _s(r['deleted_at']).isEmpty)
        .where((r) {
          if (_filter == 'received') return _s(r['assignee_id']) == me;
          if (_filter == 'sent') return _assignerId(r) == me;
          return true;
        })
        .toList();
    int rank(Map<String, dynamic> r) {
      final i = _kHandoffStatusOrder.indexOf(_s(r['status']));
      return i < 0 ? _kHandoffStatusOrder.length : i;
    }

    rows.sort((a, b) {
      final d = rank(a) - rank(b);
      if (d != 0) return d;
      final da = _s(a['due_date']);
      final db = _s(b['due_date']);
      if (da.isNotEmpty && db.isNotEmpty && da != db) return da.compareTo(db);
      if (da.isEmpty != db.isEmpty) return da.isEmpty ? 1 : -1;
      return _s(b['created_at']).compareTo(_s(a['created_at']));
    });
    return rows;
  }

  Widget _buildScaffold(
    BuildContext context,
    List<Map<String, dynamic>> rawRows,
  ) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final rows = _prepareRows(rawRows);

    final grouped = <String, List<Map<String, dynamic>>>{};
    for (final r in rows) {
      final status = _s(r['status']);
      if (!_kHandoffStatusOrder.contains(status)) continue;
      grouped.putIfAbsent(status, () => <Map<String, dynamic>>[]).add(r);
    }
    final visibleCount = grouped.values.fold<int>(0, (a, b) => a + b.length);

    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 4),
        child: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _filterChip('all', '全部', cs),
                    const SizedBox(width: 8),
                    _filterChip('received', '我收到的', cs),
                    const SizedBox(width: 8),
                    _filterChip('sent', '我发起的', cs),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Text(
                '共 $visibleCount 条',
                style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
      if (visibleCount == 0)
        SizedBox(
          height: 360,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.assignment_outlined,
                  size: 64,
                  color: cs.outlineVariant,
                ),
                const SizedBox(height: 12),
                Text('暂无交接事项', style: tt.titleMedium),
                const SizedBox(height: 6),
                Text(
                  _filter == 'all'
                      ? '点击右下角「发起交接」，把任务交给家人'
                      : '换个筛选看看，或发起一条新的交接',
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        )
      else
        for (final status in _kHandoffStatusOrder)
          if ((grouped[status] ?? const []).isNotEmpty) ...[
            _sectionHeader(context, _statusLabel(status), grouped[status]!.length),
            for (final row in grouped[status]!)
              _handoffCard(context, row),
          ],
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('家庭任务交接'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _refreshing ? null : _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('handoffs_fab'),
        onPressed: _openCreate,
        icon: const Icon(Icons.add),
        label: const Text('发起交接'),
      ),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(
            16,
            4,
            16,
            120 + MediaQuery.paddingOf(context).bottom,
          ),
          children: children,
        ),
      ),
    );
  }

  Widget _filterChip(String value, String label, ColorScheme cs) {
    final selected = _filter == value;
    return ChoiceChip(
      key: Key('handoffs_filter_$value'),
      label: Text(label),
      selected: selected,
      visualDensity: VisualDensity.compact,
      onSelected: (_) {
        if (_filter == value) return;
        setState(() => _filter = value);
      },
    );
  }

  String _statusLabel(String status) {
    switch (status) {
      case 'offered':
        return '待接手';
      case 'accepted':
        return '已接手';
      case 'completed':
        return '已完成';
      case 'declined':
        return '已拒绝';
      case 'withdrawn':
        return '已撤回';
      default:
        return status;
    }
  }

  Color _statusColor(ColorScheme cs, String status) {
    switch (status) {
      case 'offered':
        return cs.primary;
      case 'accepted':
        return cs.tertiary;
      case 'completed':
        return kSuccess;
      case 'declined':
        return kDanger;
      case 'withdrawn':
      default:
        return cs.outline;
    }
  }

  Widget _sectionHeader(BuildContext context, String label, int count) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 8),
      child: Row(
        children: [
          Text(
            label,
            style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              '$count',
              style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  Widget _statusBadge(ColorScheme cs, String status) {
    final color = _statusColor(cs, status);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Text(
        _statusLabel(status),
        style: TextStyle(
          color: color,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _handoffCard(BuildContext context, Map<String, dynamic> row) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final id = _s(row['id']);
    final title = _s(row['title']).isEmpty ? '未命名任务' : _s(row['title']);
    final note = _s(row['note']);
    final status = _s(row['status']);
    final me = _me();
    final assigner = _assignerId(row);
    final assignee = _s(row['assignee_id']);
    final acceptedBy = _s(row['accepted_by']);
    final dueRaw = _s(row['due_date']);
    final due = _parseDay(dueRaw);
    final offset = _dueOffsetDays(due);
    final isOpen = status == 'offered' || status == 'accepted';
    final overdue = isOpen && offset > 0;
    final busy = _busy.contains(id);
    final sourceType = _s(row['source_type']);
    final receipt = _s(row['receipt_no']);
    final version = _s(row['version']);

    final canAcceptOrDecline = status == 'offered' && assignee == me && me.isNotEmpty;
    final canWithdraw = status == 'offered' && assigner == me && me.isNotEmpty;
    final canComplete =
        status == 'accepted' &&
        me.isNotEmpty &&
        (acceptedBy == me || assignee == me || assigner == me);

    final metaStyle = tt.bodySmall?.copyWith(color: cs.onSurfaceVariant);
    final meta = <Widget>[
      Row(
        children: [
          Icon(Icons.person_outline, size: 14, color: cs.onSurfaceVariant),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              '发起人：${_assignerName(row)}  ·  接手人：${_assigneeName(row)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: metaStyle,
            ),
          ),
        ],
      ),
      if (dueRaw.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Row(
            children: [
              Icon(
                Icons.event_outlined,
                size: 14,
                color: overdue ? kDanger : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  _dueText(dueRaw, offset),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: overdue
                      ? metaStyle?.copyWith(
                          color: kDanger,
                          fontWeight: FontWeight.w600,
                        )
                      : metaStyle,
                ),
              ),
            ],
          ),
        ),
      Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Row(
          children: [
            Icon(Icons.link_outlined, size: 14, color: cs.onSurfaceVariant),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                '来源：${_sourceLabel(sourceType)}'
                '${status == 'completed' && receipt.isNotEmpty ? '  ·  回执号：$receipt' : ''}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: metaStyle,
              ),
            ),
          ],
        ),
      ),
    ];

    final actions = <Widget>[];
    if (canAcceptOrDecline) {
      actions.add(
        FilledButton.icon(
          key: Key('handoff_accept_$id'),
          onPressed: busy ? null : () => _respond(row, 'accept'),
          icon: const Icon(Icons.check, size: 18),
          label: Text(busy ? '处理中…' : '接受'),
        ),
      );
      actions.add(
        OutlinedButton.icon(
          key: Key('handoff_decline_$id'),
          onPressed: busy ? null : () => _respond(row, 'decline'),
          icon: const Icon(Icons.close, size: 18),
          label: const Text('拒绝'),
        ),
      );
    }
    if (canComplete) {
      actions.add(
        FilledButton.icon(
          key: Key('handoff_complete_$id'),
          onPressed: busy ? null : () => _respond(row, 'complete'),
          icon: const Icon(Icons.task_alt, size: 18),
          label: Text(busy ? '处理中…' : '完成'),
        ),
      );
    }
    if (canWithdraw) {
      actions.add(
        OutlinedButton.icon(
          key: Key('handoff_withdraw_$id'),
          onPressed: busy ? null : () => _respond(row, 'withdraw'),
          icon: const Icon(Icons.undo, size: 18),
          label: Text(busy ? '处理中…' : '撤回'),
        ),
      );
    }

    return Card(
      key: Key('handoff_card_$id'),
      margin: const EdgeInsets.only(bottom: kGapItem),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _statusBadge(cs, status),
              ],
            ),
            if (note.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  note,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            const SizedBox(height: 8),
            ...meta,
            if (actions.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.end,
                children: actions,
              ),
            ],
            if (version.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '版本 v$version',
                  style: tt.labelSmall?.copyWith(color: cs.outline),
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _dueText(String raw, int offset) {
    final base = '截止：$raw';
    if (offset > 0) return '$base（已逾期 $offset 天）';
    if (offset == 0) return '$base（今天截止）';
    if (offset == -1) return '$base（明天截止）';
    return base;
  }
}

class _CreateHandoffSheet extends StatefulWidget {
  final LifeOsApiClient client;
  final List<Map<String, dynamic>> members;
  final List<Map<String, dynamic>> todos;
  final String currentId;

  const _CreateHandoffSheet({
    required this.client,
    required this.members,
    required this.todos,
    required this.currentId,
  });

  @override
  State<_CreateHandoffSheet> createState() => _CreateHandoffSheetState();
}

class _CreateHandoffSheetState extends State<_CreateHandoffSheet> {
  final TextEditingController _titleCtrl = TextEditingController();
  final TextEditingController _noteCtrl = TextEditingController();
  String? _assigneeId;
  String _source = 'manual';
  String? _dueDate;
  bool _submitting = false;
  String? _formError;

  @override
  void dispose() {
    _titleCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  String _s(dynamic v) => v == null ? '' : v.toString().trim();

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final initial = _parseDay(_dueDate) ?? now;
    final first = DateTime(now.year - 1, 1, 1);
    final last = DateTime(now.year + 5, 12, 31);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial.isBefore(first)
          ? first
          : (initial.isAfter(last) ? last : initial),
      firstDate: first,
      lastDate: last,
    );
    if (picked != null && mounted) {
      setState(() => _dueDate = _ymd(picked));
    }
  }

  void _onSourceChanged(String? value) {
    if (value == null) return;
    setState(() {
      _source = value;
      _formError = null;
    });
    if (value == 'manual') return;
    for (final t in widget.todos) {
      if (_s(t['id']) == value) {
        final title = _s(t['title']);
        if (title.isNotEmpty) _titleCtrl.text = title;
        final due = _parseDay(_s(t['due_date']));
        if (due != null) _dueDate = _ymd(due);
        break;
      }
    }
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final title = _titleCtrl.text.trim();
    final assigneeId = _assigneeId;
    String? error;
    if (title.isEmpty) {
      error = '请填写任务标题';
    } else if (assigneeId == null || assigneeId.isEmpty) {
      error = widget.members.isEmpty ? '暂无可接手的家庭成员' : '请选择接手成员';
    } else if (assigneeId == widget.currentId) {
      error = '不能把任务交接给自己';
    }
    if (error != null) {
      setState(() => _formError = error);
      return;
    }
    setState(() {
      _submitting = true;
      _formError = null;
    });
    final note = _noteCtrl.text.trim();
    try {
      final manual = _source == 'manual';
      await widget.client.createTaskHandoff(
        assigneeId: assigneeId!,
        title: title,
        note: note.isEmpty ? null : note,
        sourceType: manual ? 'manual' : 'todo',
        sourceId: manual ? null : _source,
        dueDate: _dueDate,
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _formError = e.code == 'duplicate'
            ? '该任务已存在待处理的交接'
            : _handoffErrorText(e);
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _formError = '发起失败，请稍后重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    final hasTodos = widget.todos.isNotEmpty;
    final sourceValue = hasTodos ? _source : 'manual';
    final sourceItems = <DropdownMenuItem<String>>[
      if (hasTodos)
        for (final t in widget.todos)
          DropdownMenuItem<String>(
            value: _s(t['id']),
            child: Text(
              _s(t['title']).isEmpty ? '未命名任务' : _s(t['title']),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      const DropdownMenuItem<String>(
        value: 'manual',
        child: Text('手动填写'),
      ),
    ];
    final assigneeItems = <DropdownMenuItem<String>>[
      for (final m in widget.members)
        DropdownMenuItem<String>(
          value: _s(m['id']),
          child: Text(
            _s(m['name']).isEmpty ? _s(m['id']) : _s(m['name']),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ];

    return Padding(
      padding: EdgeInsets.only(bottom: inset),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '发起交接',
              style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              '把任务交给家人接手，对方接受后可继续处理直到完成。',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<String>(
              key: const Key('handoff_source_dropdown'),
              initialValue: sourceValue,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: '来源任务',
                border: OutlineInputBorder(),
              ),
              items: sourceItems,
              onChanged: _submitting ? null : _onSourceChanged,
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('handoff_title_field'),
              controller: _titleCtrl,
              enabled: !_submitting,
              maxLength: 500,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(
                labelText: '任务标题 *',
                hintText: '要交给家人处理的事情',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 4),
            DropdownButtonFormField<String>(
              key: const Key('handoff_assignee_dropdown'),
              initialValue: _assigneeId,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: '接手成员 *',
                border: const OutlineInputBorder(),
                helperText: assigneeItems.isEmpty ? '暂无其他家庭成员可选' : null,
              ),
              items: assigneeItems,
              onChanged: _submitting || assigneeItems.isEmpty
                  ? null
                  : (v) => setState(() {
                      _assigneeId = v;
                      _formError = null;
                    }),
            ),
            const SizedBox(height: 12),
            InkWell(
              key: const Key('handoff_due_picker'),
              borderRadius: BorderRadius.circular(kRadiusControl),
              onTap: _submitting ? null : _pickDate,
              child: InputDecorator(
                decoration: InputDecoration(
                  labelText: '截止日期（可选）',
                  border: const OutlineInputBorder(),
                  suffixIcon: _dueDate != null
                      ? IconButton(
                          tooltip: '清除日期',
                          onPressed: _submitting
                              ? null
                              : () => setState(() => _dueDate = null),
                          icon: const Icon(Icons.clear, size: 18),
                        )
                      : const Icon(Icons.event_outlined, size: 18),
                ),
                child: Text(
                  _dueDate ?? '不设置截止日期',
                  style: tt.bodyMedium?.copyWith(
                    color: _dueDate == null ? cs.onSurfaceVariant : null,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('handoff_note_field'),
              controller: _noteCtrl,
              enabled: !_submitting,
              maxLines: 3,
              maxLength: 1000,
              decoration: const InputDecoration(
                labelText: '备注（可选）',
                hintText: '交接说明、注意事项…',
                border: OutlineInputBorder(),
              ),
            ),
            if (_formError != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  _formError!,
                  key: const Key('handoff_form_error'),
                  style: tt.bodySmall?.copyWith(
                    color: cs.error,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            const SizedBox(height: 4),
            FilledButton.icon(
              key: const Key('handoff_submit_button'),
              onPressed: _submitting ? null : _submit,
              icon: _submitting
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.send_outlined, size: 18),
              label: Text(_submitting ? '发起中…' : '发起交接'),
            ),
          ],
        ),
      ),
    );
  }
}
