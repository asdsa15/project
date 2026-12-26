// 首页沿用 flutter/material.dart；SDK 对该 import 的弃用提示不适用于本次改动。
// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';

import '../../pages/handoffs_page.dart';
import '../../services/api_client.dart';
import '../../services/app_state.dart';
import '../../utils/todo_group.dart';

/// 从首页“现在做什么”直达的家庭交接记录页。
///
/// [HandoffsPage] 只能打开全部交接列表，没有单条定位/高亮入口（本次任务不改
/// 该文件），所以这里用 [AppState.taskHandoffs] 的同一份数据渲染指定 id 的
/// 记录，并用同一个 `respondTaskHandoff` 接口完成/拒绝/接受交接。
/// 同步更新由 [AppState.syncResource]('task-handoffs') 驱动，不另造数据。
class HomeFocusHandoffPage extends StatefulWidget {
  const HomeFocusHandoffPage({
    super.key,
    required this.state,
    required this.handoffId,
  });

  final AppState state;
  final String handoffId;

  @override
  State<HomeFocusHandoffPage> createState() => _HomeFocusHandoffPageState();
}

class _HomeFocusHandoffPageState extends State<HomeFocusHandoffPage> {
  bool _busy = false;

  String _s(Object? v) => v == null ? '' : v.toString().trim();

  String _me() {
    final state = widget.state;
    final id = _s(state.currentMember?['id']);
    if (id.isNotEmpty) return id;
    return _s(state.displayMemberId);
  }

  Map<String, dynamic>? _findRow() {
    for (final row in widget.state.taskHandoffs) {
      if (_s(row['id']) != widget.handoffId) continue;
      if (_s(row['deleted_at']).isNotEmpty) return null;
      return row;
    }
    return null;
  }

  String _assignerId(Map<String, dynamic> row) =>
      _s(row['assigner_id'] ?? row['owner_id']);

  String _memberName(String id, [String? fallback]) {
    if (id.isEmpty) return '—';
    for (final member in widget.state.familyMembers) {
      if (_s(member['id']) == id) {
        final name = _s(member['name']);
        if (name.isNotEmpty) return name;
      }
    }
    final current = widget.state.currentMember;
    if (current != null && _s(current['id']) == id) {
      final name = _s(current['name']);
      if (name.isNotEmpty) return name;
    }
    final fb = (fallback ?? '').trim();
    if (fb.isNotEmpty) return fb;
    return id;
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
        return status.isEmpty ? '待接手' : status;
    }
  }

  Color _statusColor(ColorScheme cs, String status) {
    switch (status) {
      case 'offered':
        return cs.primary;
      case 'accepted':
        return cs.tertiary;
      case 'declined':
        return cs.error;
      case 'withdrawn':
      default:
        return cs.outline;
    }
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

  String? _dueText(Object? raw) {
    final due = parseTodoDue(raw);
    if (due == null) return null;
    final at = due.at;
    final now = DateTime.now();
    final days = DateTime.utc(
      at.year,
      at.month,
      at.day,
    ).difference(DateTime.utc(now.year, now.month, now.day)).inDays;
    final date = '${at.year}年${at.month}月${at.day}日';
    final time = due.hasTime
        ? ' ${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}'
        : '';
    final relative = days < 0
        ? '已逾期 ${-days} 天'
        : days == 0
        ? '今天'
        : days == 1
        ? '明天'
        : days == 2
        ? '后天'
        : '$days 天后';
    return '$date$time · $relative';
  }

  String _errorText(ApiException e) {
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

  Future<void> _respond(Map<String, dynamic> row, String action) async {
    if (_busy) return;
    final state = widget.state;
    final id = _s(row['id']);
    if (id.isEmpty) return;
    final version = row['version'] is num
        ? (row['version'] as num).toInt()
        : int.tryParse(_s(row['version'])) ?? 1;

    setState(() => _busy = true);
    var success = false;
    String message;
    try {
      await state.client.respondTaskHandoff(id, action, version);
      success = true;
      message = switch (action) {
        'accept' => '已接受交接',
        'decline' => '已拒绝交接',
        'complete' => '交接已完成',
        _ => '操作成功',
      };
    } on ApiException catch (e) {
      if (e.statusCode == 409) {
        message = (e.code == 'version_conflict' || (e.code ?? '').isEmpty)
            ? '已被他人更新，已刷新最新状态'
            : _errorText(e);
      } else {
        message = _errorText(e);
      }
    } catch (_) {
      message = '操作失败，请稍后重试';
    }
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    messenger.showSnackBar(SnackBar(content: Text(message)));
    try {
      await state.syncResource('task-handoffs');
    } catch (_) {
      // 操作已成功；同步失败时保留提示，不把成功动作报成失败。
    }
    if (!mounted) return;
    setState(() => _busy = false);
    // 接受后留在本页，状态刷新为“已接手”，可继续点“完成交接”；
    // 拒绝/完成后这条不再属于“我的待办”，回到首页即可看到聚焦卡更新。
    if (success && action != 'accept') {
      if (navigator.canPop()) navigator.pop();
    }
  }

  Widget _statusPill(BuildContext context, String status) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final accent = _statusColor(cs, status);
    final base = status == 'declined' ? cs.errorContainer : cs.primaryContainer;
    final background = Color.lerp(base, cs.surface, dark ? 0.55 : 0.35)!;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Text(
          _statusLabel(status),
          style: theme.textTheme.labelMedium?.copyWith(
            color: accent,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }

  Widget _infoRow(
    BuildContext context, {
    required String label,
    required String value,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Baseline(
            baseline: theme.textTheme.bodyMedium?.fontSize ?? 14,
            baselineType: TextBaseline.alphabetic,
            child: SizedBox(
              width: 64,
              child: Text(
                label,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              value,
              style: theme.textTheme.bodyMedium?.copyWith(color: cs.onSurface),
            ),
          ),
        ],
      ),
    );
  }

  Widget _missing(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.inbox_outlined, size: 40, color: cs.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              '这条交接已结束或不存在',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '可能已被对方撤回、删除，或已在别处处理。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: <Widget>[
                FilledButton.tonal(
                  onPressed: () => Navigator.of(context).maybePop(),
                  child: const Text('返回首页'),
                ),
                TextButton(
                  onPressed: () {
                    Navigator.of(context).pushReplacement(
                      MaterialPageRoute<void>(
                        builder: (_) => HandoffsPage(state: widget.state),
                      ),
                    );
                  },
                  child: const Text('查看全部交接'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final row = _findRow();
        return Scaffold(
          appBar: AppBar(title: const Text('家庭交接')),
          body: SafeArea(
            top: false,
            child: row == null ? _missing(context) : _buildRecord(context, row),
          ),
        );
      },
    );
  }

  Widget _buildRecord(BuildContext context, Map<String, dynamic> row) {
    final state = widget.state;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;

    final title = _s(row['title'] ?? row['task_title']);
    final rawStatus = _s(row['status']).toLowerCase();
    final status = rawStatus.isEmpty ? 'offered' : rawStatus;
    final ownerId = _assignerId(row);
    final assigneeId = _s(row['assignee_id']);
    final me = _me();
    final fromName = _memberName(
      ownerId,
      _s(row['assigner_name'] ?? row['from_name'] ?? row['owner_name']),
    );
    final assigneeName = _memberName(
      assigneeId,
      _s(row['assignee_name'] ?? row['to_member_name']),
    );
    final sourceLabel = _sourceLabel(_s(row['source_type']).toLowerCase());
    final dueText = _dueText(row['due_date']);
    final note = _s(row['note']);
    final assigneeIsMe = me.isNotEmpty && assigneeId == me;
    final ownerIsMe = me.isNotEmpty && ownerId == me;

    final canAccept = status == 'offered' && assigneeIsMe && !ownerIsMe;
    final canDecline = canAccept;
    final canComplete =
        status == 'accepted' && me.isNotEmpty && (assigneeIsMe || ownerIsMe);
    final hasActions = canAccept || canDecline || canComplete;

    final String statusLine;
    if (status == 'offered' && canAccept) {
      statusLine = '对方把这个任务交接给你，接受后会出现在你的交接与待办里。';
    } else if (status == 'offered' && ownerIsMe) {
      statusLine = '已发出交接，正在等对方接手。';
    } else if (status == 'offered') {
      statusLine = '正在等对方接手。';
    } else if (status == 'accepted') {
      statusLine = assigneeIsMe ? '你已接手，完成后请点“完成交接”。' : '对方已接手，正在等她/他完成。';
    } else if (status == 'completed') {
      statusLine = '这条交接已完成。';
    } else if (status == 'declined') {
      statusLine = '这条交接已被拒绝。';
    } else if (status == 'withdrawn') {
      statusLine = '这条交接已被发起人撤回。';
    } else {
      statusLine = '当前状态：${_statusLabel(status)}。';
    }

    final cardColor = cs.surfaceContainerLow;
    final hairline = Color.lerp(cs.outlineVariant, cs.surface, 0.35)!;
    final radius = BorderRadius.circular(18);

    return ListView(
      padding: EdgeInsets.fromLTRB(
        16,
        8,
        16,
        24 + MediaQuery.paddingOf(context).bottom,
      ),
      children: <Widget>[
        Container(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
          decoration: BoxDecoration(
            color: cardColor,
            borderRadius: radius,
            border: dark ? Border.all(color: hairline) : null,
            boxShadow: dark
                ? null
                : <BoxShadow>[
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.04),
                      blurRadius: 12,
                      offset: const Offset(0, 4),
                    ),
                  ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  _statusPill(context, status),
                  Text(
                    '来自 $fromName',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                title.isEmpty ? '（未命名交接）' : title,
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                  height: 1.3,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                statusLine,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
          decoration: BoxDecoration(
            color: cardColor,
            borderRadius: radius,
            border: Border.all(color: hairline),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _infoRow(context, label: '发起人', value: fromName),
              _infoRow(context, label: '接手人', value: assigneeName),
              _infoRow(context, label: '来源', value: sourceLabel),
              if (dueText != null)
                _infoRow(context, label: '截止', value: dueText),
            ],
          ),
        ),
        if (note.isNotEmpty) ...<Widget>[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
            decoration: BoxDecoration(
              color: cardColor,
              borderRadius: radius,
              border: Border.all(color: hairline),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '交接说明',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                SelectableText(
                  note,
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 16),
        if (!hasActions)
          Text(
            '这条交接当前没有需要你确认的操作。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          )
        else if (!state.isConfigured)
          Text(
            '当前离线或未登录，暂时无法提交交接操作。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: <Widget>[
            if (canAccept)
              FilledButton.icon(
                key: const ValueKey<String>('home_focus_handoff_accept'),
                onPressed: state.isConfigured && !_busy
                    ? () => _respond(row, 'accept')
                    : null,
                icon: const Icon(Icons.check_rounded),
                label: const Text('接受交接'),
              ),
            if (canComplete)
              FilledButton.icon(
                key: const ValueKey<String>('home_focus_handoff_complete'),
                onPressed: state.isConfigured && !_busy
                    ? () => _respond(row, 'complete')
                    : null,
                icon: const Icon(Icons.task_alt_rounded),
                label: const Text('完成交接'),
              ),
            if (canDecline)
              OutlinedButton.icon(
                key: const ValueKey<String>('home_focus_handoff_decline'),
                onPressed: state.isConfigured && !_busy
                    ? () => _respond(row, 'decline')
                    : null,
                icon: const Icon(Icons.close_rounded),
                label: const Text('拒绝'),
              ),
          ],
        ),
        if (_busy) ...<Widget>[
          const SizedBox(height: 12),
          const LinearProgressIndicator(),
        ],
      ],
    );
  }
}
