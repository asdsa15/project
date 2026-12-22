// 资产维护与票据页（v2.0）：维护计划（新增 / 编辑 / 删除 / 标记完成 / 到期高亮）
// + 维修维护历史日志 + 票据 / 说明书文档（新增 / 复制链接 / 打开 / 删除）。

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_state.dart';
import '../services/v20_service.dart';
import '../theme/tokens.dart';
import '../widgets/common/app_async_view.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_section_title.dart';

/// 某资产的「维护与票据」页。
class AssetMaintenancePage extends StatefulWidget {
  const AssetMaintenancePage({
    super.key,
    required this.state,
    required this.assetId,
    this.assetName,
    this.service,
    this.now,
  });

  final AppState state;
  final String assetId;
  final String? assetName;

  /// 测试注入；为 null 时用 `state.client` 的 baseUrl/apiKey 新建 [V20Service]。
  final V20Service? service;

  /// 测试注入的当前时间（用于逾期/今天/剩余天数与默认完成日期）。
  final DateTime Function()? now;

  @override
  State<AssetMaintenancePage> createState() => _AssetMaintenancePageState();
}

class _AssetMaintenancePageState extends State<AssetMaintenancePage> {
  late final V20Service _service;
  V20AssetMaintenance? _data;
  List<Map<String, dynamic>> _documents = const <Map<String, dynamic>>[];
  bool _loading = true;
  String? _error;
  bool _busy = false;

  DateTime get _now => (widget.now ?? DateTime.now)();

  String get _today => shanghaiTodayYmd(_now);

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? V20Service.fromClient(widget.state.client);
    _load();
  }

  // ---- 数据加载 -----------------------------------------------------------

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      if (_data == null) _loading = true;
      _error = null;
    });
    try {
      final results = await Future.wait<Object>(<Future<Object>>[
        _service.getAssetMaintenance(widget.assetId),
        _service.listAssetDocuments(widget.assetId),
      ]);
      if (!mounted) return;
      setState(() {
        _data = results[0] as V20AssetMaintenance;
        final docs = results[1] as List<Map<String, dynamic>>;
        _documents = docs;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      final msg = describeV20Error(e, fallback: '加载失败，请稍后重试');
      if (_data == null) {
        setState(() {
          _loading = false;
          _error = msg;
        });
      } else {
        setState(() => _loading = false);
        _toast('刷新失败：$msg');
      }
    }
  }

  // ---- 通用小工具 ---------------------------------------------------------

  void _toast(String msg) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg)));
  }

  String get _assetName {
    final fromServer = _data?.assetName.trim() ?? '';
    if (fromServer.isNotEmpty) return fromServer;
    final fromArg = widget.assetName?.trim() ?? '';
    return fromArg.isNotEmpty ? fromArg : '资产';
  }

  String _memberName(dynamic rawId) {
    final id = rawId?.toString().trim() ?? '';
    if (id.isEmpty) return '未指定';
    for (final m in widget.state.familyMembers) {
      if (m['id']?.toString() == id) {
        final name = m['name']?.toString().trim() ?? '';
        if (name.isNotEmpty) return name;
      }
    }
    final me = widget.state.currentMember;
    if (me != null && me['id']?.toString() == id) {
      final name = me['name']?.toString().trim() ?? '';
      if (name.isNotEmpty) return name;
    }
    return '成员 $id';
  }

  String _fullUrl(String raw) {
    final t = raw.trim();
    if (t.startsWith('http://') || t.startsWith('https://')) return t;
    final base = _service.baseUrl;
    return t.startsWith('/') ? '$base$t' : '$base/$t';
  }

  Future<void> _copyText(String text, {String success = '链接已复制'}) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      _toast(success);
    } catch (_) {
      _toast('复制失败，请长按链接手动复制');
    }
  }

  Future<void> _openLink(String raw) async {
    final full = _fullUrl(raw);
    var opened = false;
    try {
      opened = await launchUrl(
        Uri.parse(full),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      opened = false;
    }
    if (!opened && mounted) {
      await _copyText(full, success: '无法打开链接，已复制地址');
    }
  }

  // ---- 计划：新增 / 编辑 / 删除 / 完成 ------------------------------------

  Future<void> _openPlanForm({Map<String, dynamic>? plan}) async {
    if (_busy) return;
    final editing = plan != null;
    final planId = plan?['id']?.toString() ?? '';
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _PlanFormSheet(
        title: editing ? '编辑维护计划' : '新增维护计划',
        initial: plan,
        members: widget.state.familyMembers,
        onSubmit: (body) async {
          if (editing) {
            await _service.updateMaintenancePlan(planId, body);
          } else {
            await _service.createMaintenancePlan(widget.assetId, body);
          }
        },
      ),
    );
    if (saved == true && mounted) {
      _toast(editing ? '已保存修改' : '已新增维护计划');
      await _load();
    }
  }

  Future<void> _deletePlan(Map<String, dynamic> plan) async {
    if (_busy) return;
    final id = plan['id']?.toString() ?? '';
    if (id.isEmpty) return;
    final title = (plan['title']?.toString().trim().isNotEmpty ?? false)
        ? plan['title'].toString().trim()
        : '该维护计划';
    final cs = Theme.of(context).colorScheme;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除维护计划'),
        content: Text('确定删除「$title」吗？删除后将不再提醒到期。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('plan-delete-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: cs.error,
              foregroundColor: cs.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await _service.deleteMaintenancePlan(id);
      if (!mounted) return;
      _toast('已删除维护计划');
      await _load();
    } catch (e) {
      if (!mounted) return;
      _toast(describeV20Error(e, fallback: '删除失败，请稍后重试'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openComplete(Map<String, dynamic> plan) async {
    final id = plan['id']?.toString() ?? '';
    if (id.isEmpty) return;
    final title = (plan['title']?.toString().trim().isNotEmpty ?? false)
        ? plan['title'].toString().trim()
        : '维护计划';
    final result = await showModalBottomSheet<V20MaintenanceCompleteResult>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _CompleteSheet(
        planTitle: title,
        today: _today,
        onSubmit: (doneAt, costCents, note) => _service.completeMaintenancePlan(
          id,
          doneAt: doneAt,
          costCents: costCents,
          note: note,
        ),
      ),
    );
    if (result != null && mounted) {
      final next = result.nextDueDate;
      _toast(
        next != null && next.isNotEmpty ? '已完成本次维护，下次到期：$next' : '已完成本次维护',
      );
      await _load();
    }
  }

  // ---- 文档：新增 / 删除 ---------------------------------------------------

  Future<void> _openDocForm() async {
    if (_busy) return;
    final created = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _DocFormSheet(
        assetName: _assetName,
        onSubmit: (body) => _service.createAssetDocument(widget.assetId, body),
      ),
    );
    if (created == true && mounted) {
      _toast('已新增文档');
      await _load();
    }
  }

  Future<void> _deleteDocument(Map<String, dynamic> doc) async {
    if (_busy) return;
    final id = doc['id']?.toString() ?? '';
    if (id.isEmpty) return;
    final title = (doc['title']?.toString().trim().isNotEmpty ?? false)
        ? doc['title'].toString().trim()
        : '该文档';
    final cs = Theme.of(context).colorScheme;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除票据文档'),
        content: Text('确定删除「$title」吗？删除后无法恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('doc-delete-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: cs.error,
              foregroundColor: cs.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await _service.deleteAssetDocument(id);
      if (!mounted) return;
      _toast('已删除文档');
      await _load();
    } catch (e) {
      if (!mounted) return;
      _toast(describeV20Error(e, fallback: '删除失败，请稍后重试'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ---- 构建 ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('维护与票据')),
      body: RefreshIndicator(
        onRefresh: _load,
        child: _buildBody(context),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final data = _data;
    if (data == null) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(kGapPage, 16, kGapPage, 32),
        children: [
          AppAsyncView(
            loading: _loading,
            error: _error,
            isEmpty: false,
            onRetry: _loading ? null : _load,
            emptyBuilder: (_) => const SizedBox.shrink(),
            child: const SizedBox.shrink(),
          ),
        ],
      );
    }

    final cs = Theme.of(context).colorScheme;
    final plans = data.plans;
    final logs = data.logs;
    final docs = _documents;
    final upcoming = data.nextDueDate;

    return ListView(
      key: const ValueKey('asset-maintenance-list'),
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(kGapPage, kGapItem, kGapPage, 40),
      children: [
        // 资产概要
        AppCard(
          key: const ValueKey('asset-maintenance-header'),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(kRadiusControl),
                ),
                child: Icon(Icons.build_circle_outlined, color: cs.primary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _assetName,
                      key: const ValueKey('asset-maintenance-name'),
                      style: kSectionTitleStyle.copyWith(color: cs.onSurface),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${plans.length} 项维护计划 · ${docs.length} 份票据文档',
                      style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                    ),
                    if (upcoming != null && upcoming.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        '最近到期：$upcoming',
                        style: kCaptionStyle.copyWith(
                          color: cs.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),

        // 维护计划
        AppSectionTitle(
          '维护计划',
          trailing: TextButton.icon(
            key: const ValueKey('maintenance-add-plan'),
            onPressed: _busy ? null : () => _openPlanForm(),
            icon: const Icon(Icons.add, size: 18),
            label: const Text('新增计划'),
          ),
        ),
        if (plans.isEmpty)
          AppCard(
            padding: EdgeInsets.zero,
            child: AppEmptyState(
              key: const ValueKey('maintenance-plans-empty'),
              compact: true,
              icon: Icons.event_repeat_outlined,
              title: '还没有维护计划',
              message: '给「$_assetName」定个保养节奏，到期会提醒。',
              actionLabel: '新增计划',
              onAction: _busy ? null : () => _openPlanForm(),
            ),
          )
        else
          ...plans.map(
            (p) => _PlanCard(
              plan: p,
              today: _today,
              assigneeName: _memberName(p['default_assignee_id']),
              busy: _busy,
              onComplete: () => _openComplete(p),
              onEdit: () => _openPlanForm(plan: p),
              onDelete: () => _deletePlan(p),
            ),
          ),

        // 维护历史
        const AppSectionTitle('维护 / 维修历史'),
        if (logs.isEmpty)
          AppCard(
            padding: EdgeInsets.zero,
            child: AppEmptyState(
              key: const ValueKey('maintenance-logs-empty'),
              compact: true,
              icon: Icons.history,
              title: '还没有维护记录',
              message: '完成一次维护后，这里会留下时间、费用和备注。',
            ),
          )
        else
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < logs.length; i++) ...[
                  if (i > 0) Divider(height: 18, color: _dividerOf(cs)),
                  _LogRow(
                    log: logs[i],
                    fallbackTitle: data.planTitleOf(logs[i]['plan_id']?.toString()),
                    doneByName: _memberName(logs[i]['done_by']),
                  ),
                ],
              ],
            ),
          ),

        // 票据与说明书
        AppSectionTitle(
          '票据与说明书',
          trailing: TextButton.icon(
            key: const ValueKey('doc-add'),
            onPressed: _busy ? null : _openDocForm,
            icon: const Icon(Icons.add, size: 18),
            label: const Text('新增文档'),
          ),
        ),
        if (docs.isEmpty)
          AppCard(
            padding: EdgeInsets.zero,
            child: AppEmptyState(
              key: const ValueKey('asset-docs-empty'),
              compact: true,
              icon: Icons.receipt_long_outlined,
              title: '还没有票据或说明书',
              message: '把发票、保修卡、维修单和说明书的链接存进来，随时能查。',
              actionLabel: '新增文档',
              onAction: _busy ? null : _openDocForm,
            ),
          )
        else
          ...docs.map(
            (d) => _DocCard(
              doc: d,
              busy: _busy,
              onCopy: (raw) => _copyText(_fullUrl(raw)),
              onOpen: _openLink,
              onDelete: () => _deleteDocument(d),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          child: Text(
            '「全家可见」的票据所有家庭成员都能查看，仅上传者本人可删除；「仅自己可见」的票据只有你能看到和删除。',
            style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 计划卡片
// ---------------------------------------------------------------------------

class _DueInfo {
  const _DueInfo(this.label, this.kind);

  final String label;

  /// 0 中性（未设置） / 1 逾期 / 2 今天 / 3 剩余天数。
  final int kind;

  factory _DueInfo.of({
    required String today,
    required String? nextDue,
    required String scheduleType,
  }) {
    if (nextDue == null || nextDue.isEmpty) {
      return _DueInfo(
        scheduleType == 'after_completion' ? '完成后推算' : '未设到期日',
        0,
      );
    }
    final normalized = normalizeV20Ymd(nextDue);
    if (normalized == null) return const _DueInfo('日期格式异常', 1);
    final days = daysBetweenYmd(today, normalized);
    if (days < 0) return _DueInfo('已逾期 ${-days} 天', 1);
    if (days == 0) return const _DueInfo('今天到期', 2);
    return _DueInfo('还剩 $days 天', 3);
  }

  Color foreground(ColorScheme cs) {
    switch (kind) {
      case 1:
        return cs.onErrorContainer;
      case 2:
        return cs.brightness == Brightness.dark
            ? kWarning
            : const Color(0xFF8A4B22);
      case 3:
        return cs.brightness == Brightness.dark
            ? kSage
            : const Color(0xFF2F6B4F);
      default:
        return cs.onSurfaceVariant;
    }
  }

  Color background(ColorScheme cs) {
    switch (kind) {
      case 1:
        return cs.errorContainer;
      case 2:
        return kWarning.withValues(
          alpha: cs.brightness == Brightness.dark ? 0.22 : 0.18,
        );
      case 3:
        return kSage.withValues(
          alpha: cs.brightness == Brightness.dark ? 0.22 : 0.16,
        );
      default:
        return _mutedOf(cs);
    }
  }
}

class _PlanCard extends StatelessWidget {
  const _PlanCard({
    required this.plan,
    required this.today,
    required this.assigneeName,
    required this.busy,
    required this.onComplete,
    required this.onEdit,
    required this.onDelete,
  });

  final Map<String, dynamic> plan;
  final String today;
  final String assigneeName;
  final bool busy;
  final VoidCallback onComplete;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final id = plan['id']?.toString() ?? '';
    final rawTitle = plan['title']?.toString().trim() ?? '';
    final title = rawTitle.isEmpty ? '未命名计划' : rawTitle;
    final scheduleType = plan['schedule_type']?.toString() ?? 'fixed_interval';
    final intervalDays = plan['interval_days'];
    final rawNextDue = plan['next_due_date']?.toString().trim() ?? '';
    final rawLastDone = plan['last_done_at']?.toString().trim() ?? '';
    final notes = plan['notes']?.toString().trim() ?? '';
    final due = _DueInfo.of(
      today: today,
      nextDue: rawNextDue.isEmpty ? null : rawNextDue,
      scheduleType: scheduleType,
    );

    return AppCard(
      key: ValueKey('maintenance-plan-$id'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    title,
                    style: kSectionTitleStyle.copyWith(color: cs.onSurface),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _pill(
                context,
                due.label,
                key: ValueKey('maintenance-due-$id'),
                fg: due.foreground(cs),
                bg: due.background(cs),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _pill(
                context,
                maintenanceScheduleLabel(scheduleType),
                fg: cs.onSurfaceVariant,
                bg: _mutedOf(cs),
              ),
              _pill(
                context,
                '每 ${intervalDays ?? '-'} 天',
                key: ValueKey('maintenance-interval-$id'),
                fg: cs.onPrimaryContainer,
                bg: cs.primaryContainer,
              ),
              if (rawLastDone.isNotEmpty)
                _pill(
                  context,
                  '上次完成 $rawLastDone',
                  fg: cs.onSurfaceVariant,
                  bg: _mutedOf(cs),
                ),
            ],
          ),
          const SizedBox(height: 8),
          _kv(
            context,
            Icons.event_outlined,
            '下次到期：${rawNextDue.isEmpty ? (scheduleType == 'after_completion' ? '完成后推算' : '未设置') : rawNextDue}',
            key: ValueKey('maintenance-next-due-$id'),
          ),
          const SizedBox(height: 4),
          _kv(
            context,
            Icons.person_outline,
            '默认负责人：$assigneeName',
            key: ValueKey('maintenance-assignee-$id'),
          ),
          if (notes.isNotEmpty) ...[
            const SizedBox(height: 4),
            _kv(context, Icons.notes_outlined, '备注：$notes'),
          ],
          const SizedBox(height: 8),
          Divider(height: 1, color: _dividerOf(cs)),
          const SizedBox(height: 4),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 2,
            runSpacing: 0,
            children: [
              _actionButton(
                key: ValueKey('maintenance-complete-$id'),
                icon: Icons.check_circle_outline,
                label: '标记完成',
                color: cs.primary,
                onPressed: busy ? null : onComplete,
              ),
              _actionButton(
                key: ValueKey('maintenance-edit-$id'),
                icon: Icons.edit_outlined,
                label: '编辑',
                onPressed: busy ? null : onEdit,
              ),
              _actionButton(
                key: ValueKey('maintenance-delete-$id'),
                icon: Icons.delete_outline,
                label: '删除',
                color: cs.error,
                onPressed: busy ? null : onDelete,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 历史日志行
// ---------------------------------------------------------------------------

class _LogRow extends StatelessWidget {
  const _LogRow({
    required this.log,
    required this.fallbackTitle,
    required this.doneByName,
  });

  final Map<String, dynamic> log;
  final String? fallbackTitle;
  final String doneByName;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final id = log['id']?.toString() ?? '';
    final rawTitle = log['plan_title']?.toString().trim() ?? '';
    final title = rawTitle.isNotEmpty
        ? rawTitle
        : ((fallbackTitle ?? '').trim().isNotEmpty ? fallbackTitle!.trim() : '维护记录');
    final doneAt = log['done_at']?.toString() ?? '';
    final cost = formatCostCents(log['cost_cents']);
    final note = log['note']?.toString().trim() ?? '';
    final doneBy = log['done_by']?.toString() ?? '';
    final meta = <String>[
      doneAt,
      cost ?? '',
      doneBy.isNotEmpty ? doneByName : '',
    ].where((s) => s.isNotEmpty).join(' · ');

    return Padding(
      key: ValueKey('maintenance-log-$id'),
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: kSage.withValues(alpha: 0.14),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.check, size: 18, color: kSage),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                    color: cs.onSurface,
                  ),
                ),
                if (meta.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    meta,
                    style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                  ),
                ],
                if (note.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    note,
                    style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 票据 / 文档卡片
// ---------------------------------------------------------------------------

class _DocCard extends StatelessWidget {
  const _DocCard({
    required this.doc,
    required this.busy,
    required this.onCopy,
    required this.onOpen,
    required this.onDelete,
  });

  final Map<String, dynamic> doc;
  final bool busy;
  final void Function(String rawUrl) onCopy;
  final void Function(String rawUrl) onOpen;
  final VoidCallback onDelete;

  IconData _iconFor(String? type) {
    switch (type) {
      case 'invoice':
        return Icons.receipt_long_outlined;
      case 'manual':
        return Icons.menu_book_outlined;
      case 'warranty':
        return Icons.verified_outlined;
      case 'repair':
        return Icons.handyman_outlined;
      default:
        return Icons.attach_file;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final id = doc['id']?.toString() ?? '';
    final rawTitle = doc['title']?.toString().trim() ?? '';
    final title = rawTitle.isEmpty ? '未命名文档' : rawTitle;
    final docType = doc['doc_type']?.toString();
    final visibility = doc['visibility']?.toString();
    final ocr = doc['ocr_summary']?.toString().trim() ?? '';
    final rawUrl = doc['file_url']?.toString().trim() ?? '';

    return AppCard(
      key: ValueKey('asset-doc-$id'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(_iconFor(docType), color: cs.primary, size: 22),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 15,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _pill(
                          context,
                          assetDocTypeLabel(docType),
                          key: ValueKey('doc-type-$id'),
                          fg: cs.onPrimaryContainer,
                          bg: cs.primaryContainer,
                        ),
                        _pill(
                          context,
                          docVisibilityLabel(visibility),
                          key: ValueKey('doc-visibility-$id'),
                          fg: cs.onSurfaceVariant,
                          bg: _mutedOf(cs),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                key: ValueKey('doc-delete-$id'),
                onPressed: busy ? null : onDelete,
                tooltip: '删除文档',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.delete_outline, size: 20, color: cs.error),
              ),
            ],
          ),
          if (ocr.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: _mutedOf(cs),
                borderRadius: BorderRadius.circular(kRadiusControl),
              ),
              child: Text(
                ocr,
                style: kCaptionStyle.copyWith(
                  color: cs.onSurfaceVariant,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ),
          ],
          if (rawUrl.isNotEmpty) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Icon(Icons.link, size: 16, color: cs.onSurfaceVariant),
                const SizedBox(width: 6),
                Expanded(
                  child: InkWell(
                    onTap: busy ? null : () => onOpen(rawUrl),
                    child: Text(
                      rawUrl,
                      key: ValueKey('doc-url-$id'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: kCaptionStyle.copyWith(
                        color: cs.primary,
                        decoration: TextDecoration.underline,
                        decorationColor: cs.primary,
                      ),
                    ),
                  ),
                ),
                TextButton(
                  key: ValueKey('doc-copy-$id'),
                  onPressed: busy ? null : () => onCopy(rawUrl),
                  style: _compactButtonStyle,
                  child: const Text('复制'),
                ),
                TextButton(
                  key: ValueKey('doc-open-$id'),
                  onPressed: busy ? null : () => onOpen(rawUrl),
                  style: _compactButtonStyle,
                  child: const Text('打开'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 新增 / 编辑计划底部弹窗
// ---------------------------------------------------------------------------

class _PlanFormSheet extends StatefulWidget {
  const _PlanFormSheet({
    required this.title,
    required this.initial,
    required this.members,
    required this.onSubmit,
  });

  final String title;
  final Map<String, dynamic>? initial;
  final List<Map<String, dynamic>> members;
  final Future<void> Function(Map<String, dynamic> body) onSubmit;

  @override
  State<_PlanFormSheet> createState() => _PlanFormSheetState();
}

class _PlanFormSheetState extends State<_PlanFormSheet> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _intervalCtrl;
  late final TextEditingController _nextDueCtrl;
  late final TextEditingController _lastDoneCtrl;
  late final TextEditingController _notesCtrl;
  late final List<Map<String, dynamic>> _members;
  String _scheduleType = 'fixed_interval';
  String _assigneeId = '';
  bool _saving = false;
  String? _formError;

  @override
  void initState() {
    super.initState();
    final p = widget.initial;
    _titleCtrl = TextEditingController(text: p?['title']?.toString() ?? '');
    _intervalCtrl = TextEditingController(
      text: p == null ? '30' : (p['interval_days']?.toString() ?? '30'),
    );
    _nextDueCtrl = TextEditingController(
      text: p?['next_due_date']?.toString() ?? '',
    );
    _lastDoneCtrl = TextEditingController(
      text: p?['last_done_at']?.toString() ?? '',
    );
    _notesCtrl = TextEditingController(text: p?['notes']?.toString() ?? '');
    final st = p?['schedule_type']?.toString() ?? 'fixed_interval';
    _scheduleType = kMaintenanceScheduleTypes.contains(st)
        ? st
        : 'fixed_interval';
    _members = List<Map<String, dynamic>>.of(widget.members);
    final initialAssignee = p?['default_assignee_id']?.toString() ?? '';
    if (initialAssignee.isNotEmpty &&
        !_members.any((m) => m['id']?.toString() == initialAssignee)) {
      // 负责人已不在成员列表里：保留原值，避免编辑时被静默清空。
      _members.add(<String, dynamic>{
        'id': initialAssignee,
        'name': '成员 $initialAssignee',
      });
    }
    _assigneeId =
        initialAssignee.isNotEmpty &&
            _members.any((m) => m['id']?.toString() == initialAssignee)
        ? initialAssignee
        : '';
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _intervalCtrl.dispose();
    _nextDueCtrl.dispose();
    _lastDoneCtrl.dispose();
    _notesCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final title = _titleCtrl.text.trim();
    final interval = int.tryParse(_intervalCtrl.text.trim());
    final nextDueRaw = _nextDueCtrl.text.trim();
    final lastDoneRaw = _lastDoneCtrl.text.trim();
    final notes = _notesCtrl.text.trim();

    String? err;
    String? nextDue;
    String? lastDone;
    if (title.isEmpty) {
      err = '请填写计划标题';
    } else if (interval == null || interval < 1) {
      err = '间隔天数需为不小于 1 的整数';
    } else if (interval > 36500) {
      err = '间隔天数不能超过 36500 天';
    } else if (nextDueRaw.isNotEmpty &&
        (nextDue = normalizeV20Ymd(nextDueRaw)) == null) {
      err = '下次到期日格式应为 YYYY-MM-DD（如 2027-01-15）';
    } else if (lastDoneRaw.isNotEmpty &&
        (lastDone = normalizeV20Ymd(lastDoneRaw)) == null) {
      err = '上次完成日格式应为 YYYY-MM-DD（如 2026-12-01）';
    } else if (_scheduleType == 'fixed_interval' &&
        nextDueRaw.isEmpty &&
        lastDoneRaw.isEmpty) {
      err = '固定周期计划需填写「下次到期日」或「上次完成日」';
    } else if (notes.length > 2000) {
      err = '备注最长 2000 字';
    }
    if (err != null) {
      setState(() => _formError = err);
      return;
    }

    final body = <String, dynamic>{
      'title': title,
      'schedule_type': _scheduleType,
      'interval_days': interval,
      'next_due_date': nextDue,
      'last_done_at': lastDone,
      'default_assignee_id': _assigneeId.isEmpty ? null : _assigneeId,
      'notes': notes.isEmpty ? null : notes,
    };
    setState(() {
      _saving = true;
      _formError = null;
    });
    try {
      await widget.onSubmit(body);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _formError = describeV20Error(e, fallback: '保存失败，请稍后重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Container(
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(kRadiusSheet),
          ),
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: cs.outlineVariant,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  widget.title,
                  style: kSectionTitleStyle.copyWith(color: cs.onSurface),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('plan-form-title'),
                  controller: _titleCtrl,
                  maxLength: 200,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '计划标题 *',
                    hintText: '例如：更换滤芯 / 年度保养',
                    counterText: '',
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '周期类型',
                  style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final t in kMaintenanceScheduleTypes)
                      ChoiceChip(
                        key: ValueKey('plan-form-schedule-$t'),
                        label: Text(kMaintenanceScheduleLabels[t] ?? t),
                        selected: _scheduleType == t,
                        onSelected: _saving
                            ? null
                            : (_) => setState(() => _scheduleType = t),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  _scheduleType == 'fixed_interval'
                      ? '固定周期：按间隔天数循环，下次到期日以填写的日期为准。'
                      : '完成后推算：从完成当天/上次完成日起，按间隔天数推算下次到期日。',
                  style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('plan-form-interval'),
                  controller: _intervalCtrl,
                  keyboardType: TextInputType.number,
                  inputFormatters: <TextInputFormatter>[
                    FilteringTextInputFormatter.digitsOnly,
                  ],
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '间隔天数 *',
                    suffixText: '天',
                    helperText: '不小于 1 的整数（1 ~ 36500）',
                  ),
                ),
                const SizedBox(height: 4),
                TextField(
                  key: const ValueKey('plan-form-next-due'),
                  controller: _nextDueCtrl,
                  keyboardType: TextInputType.datetime,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: '下次到期日（YYYY-MM-DD）',
                    hintText: '例如 2027-01-15',
                    helperText: _scheduleType == 'fixed_interval'
                        ? '固定周期需填写本项或「上次完成日」'
                        : '可留空，完成后自动推算',
                  ),
                ),
                const SizedBox(height: 4),
                TextField(
                  key: const ValueKey('plan-form-last-done'),
                  controller: _lastDoneCtrl,
                  keyboardType: TextInputType.datetime,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '上次完成日（YYYY-MM-DD，可选）',
                    hintText: '例如 2026-12-01',
                  ),
                ),
                const SizedBox(height: 4),
                if (_members.isNotEmpty) ...[
                  DropdownButtonFormField<String>(
                    key: const ValueKey('plan-form-assignee'),
                    initialValue: _assigneeId,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '默认负责人'),
                    items: <DropdownMenuItem<String>>[
                      const DropdownMenuItem<String>(
                        value: '',
                        child: Text('未指定'),
                      ),
                      for (final m in _members)
                        DropdownMenuItem<String>(
                          value: m['id']?.toString() ?? '',
                          child: Text(
                            (m['name']?.toString().trim().isNotEmpty ?? false)
                                ? m['name'].toString().trim()
                                : '成员',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: _saving
                        ? null
                        : (v) => setState(() => _assigneeId = v ?? ''),
                  ),
                  const SizedBox(height: 4),
                ],
                TextField(
                  key: const ValueKey('plan-form-notes'),
                  controller: _notesCtrl,
                  maxLines: 2,
                  maxLength: 2000,
                  decoration: const InputDecoration(
                    labelText: '备注（可选）',
                    hintText: '例如：滤芯型号、保修电话',
                    counterText: '',
                  ),
                ),
                if (_formError != null) ...[
                  const SizedBox(height: 8),
                  _FormErrorBox(
                    key: const ValueKey('plan-form-error'),
                    message: _formError!,
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _saving
                            ? null
                            : () => Navigator.of(context).pop(false),
                        child: const Text('取消'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        key: const ValueKey('plan-form-submit'),
                        onPressed: _saving ? null : _submit,
                        child: _saving
                            ? SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: cs.onPrimary,
                                ),
                              )
                            : Text(widget.initial == null ? '保存计划' : '保存修改'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 标记完成底部弹窗
// ---------------------------------------------------------------------------

class _CompleteSheet extends StatefulWidget {
  const _CompleteSheet({
    required this.planTitle,
    required this.today,
    required this.onSubmit,
  });

  final String planTitle;
  final String today;
  final Future<V20MaintenanceCompleteResult> Function(
    String? doneAt,
    int? costCents,
    String? note,
  )
  onSubmit;

  @override
  State<_CompleteSheet> createState() => _CompleteSheetState();
}

class _CompleteSheetState extends State<_CompleteSheet> {
  late final TextEditingController _doneAtCtrl;
  late final TextEditingController _costCtrl;
  late final TextEditingController _noteCtrl;
  bool _saving = false;
  String? _formError;

  @override
  void initState() {
    super.initState();
    _doneAtCtrl = TextEditingController(text: widget.today);
    _costCtrl = TextEditingController();
    _noteCtrl = TextEditingController();
  }

  @override
  void dispose() {
    _doneAtCtrl.dispose();
    _costCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final doneAtRaw = _doneAtCtrl.text.trim();
    final costRaw = _costCtrl.text.trim();
    final note = _noteCtrl.text.trim();

    String? err;
    String? doneAt;
    int? costCents;
    if (doneAtRaw.isNotEmpty) {
      doneAt = normalizeV20Ymd(doneAtRaw);
      if (doneAt == null) {
        err = '完成日期格式应为 YYYY-MM-DD（如 ${widget.today}）';
      }
    }
    if (err == null && costRaw.isNotEmpty) {
      final cleaned = costRaw.replaceAll(',', '').replaceAll('¥', '').trim();
      final value = double.tryParse(cleaned);
      if (value == null || value.isNaN || value.isInfinite || value < 0) {
        err = '费用需为不小于 0 的数字（元）';
      } else if (value > 10000000000) {
        err = '费用金额过大，请检查后重填';
      } else if (((value * 100) - (value * 100).round()).abs() > 1e-6) {
        err = '费用最多保留两位小数';
      } else {
        costCents = (value * 100).round();
      }
    }
    if (err == null && note.length > 2000) {
      err = '备注最长 2000 字';
    }
    if (err != null) {
      setState(() => _formError = err);
      return;
    }

    setState(() {
      _saving = true;
      _formError = null;
    });
    try {
      final res = await widget.onSubmit(doneAt, costCents, note.isEmpty ? null : note);
      if (!mounted) return;
      Navigator.of(context).pop(res);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _formError = describeV20Error(e, fallback: '提交失败，请稍后重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Container(
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(kRadiusSheet),
          ),
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: cs.outlineVariant,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '标记完成',
                  style: kSectionTitleStyle.copyWith(color: cs.onSurface),
                ),
                const SizedBox(height: 4),
                Text(
                  '「${widget.planTitle}」完成后会写入维护历史，并按间隔天数推算下次到期日。',
                  style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('complete-form-done-at'),
                  controller: _doneAtCtrl,
                  keyboardType: TextInputType.datetime,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '完成日期（YYYY-MM-DD）',
                    hintText: '默认今天',
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('complete-form-cost'),
                  controller: _costCtrl,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '费用（元，可选）',
                    hintText: '例如 128.50',
                    prefixText: '¥ ',
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('complete-form-note'),
                  controller: _noteCtrl,
                  maxLines: 2,
                  maxLength: 2000,
                  decoration: const InputDecoration(
                    labelText: '备注（可选）',
                    hintText: '例如：换了原厂滤芯，服务电话 xxx',
                    counterText: '',
                  ),
                ),
                if (_formError != null) ...[
                  const SizedBox(height: 8),
                  _FormErrorBox(
                    key: const ValueKey('complete-form-error'),
                    message: _formError!,
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _saving
                            ? null
                            : () => Navigator.of(context).pop(),
                        child: const Text('取消'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        key: const ValueKey('complete-form-submit'),
                        onPressed: _saving ? null : _submit,
                        child: _saving
                            ? SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: cs.onPrimary,
                                ),
                              )
                            : const Text('确认完成'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 新增文档底部弹窗
// ---------------------------------------------------------------------------

class _DocFormSheet extends StatefulWidget {
  const _DocFormSheet({required this.assetName, required this.onSubmit});

  final String assetName;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic> body)
  onSubmit;

  @override
  State<_DocFormSheet> createState() => _DocFormSheetState();
}

class _DocFormSheetState extends State<_DocFormSheet> {
  final TextEditingController _titleCtrl = TextEditingController();
  final TextEditingController _urlCtrl = TextEditingController();
  final TextEditingController _ocrCtrl = TextEditingController();
  String _docType = 'invoice';
  String _visibility = 'family';
  bool _saving = false;
  String? _formError;

  @override
  void dispose() {
    _titleCtrl.dispose();
    _urlCtrl.dispose();
    _ocrCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final title = _titleCtrl.text.trim();
    final url = _urlCtrl.text.trim();
    final ocr = _ocrCtrl.text.trim();
    String? err;
    if (title.isEmpty) {
      err = '请填写文档标题';
    } else if (title.length > 200) {
      err = '标题最长 200 字';
    } else if (url.length > 2000) {
      err = '文件链接最长 2000 字符';
    } else if (ocr.length > 10000) {
      err = 'OCR 摘要最长 10000 字';
    }
    if (err != null) {
      setState(() => _formError = err);
      return;
    }
    final body = <String, dynamic>{
      'title': title,
      'doc_type': _docType,
      'visibility': _visibility,
      if (url.isNotEmpty) 'file_url': url,
      if (ocr.isNotEmpty) 'ocr_summary': ocr,
    };
    setState(() {
      _saving = true;
      _formError = null;
    });
    try {
      await widget.onSubmit(body);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _formError = describeV20Error(e, fallback: '保存失败，请稍后重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Container(
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: const BorderRadius.vertical(
            top: Radius.circular(kRadiusSheet),
          ),
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: cs.outlineVariant,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '新增票据 / 说明书',
                  style: kSectionTitleStyle.copyWith(color: cs.onSurface),
                ),
                const SizedBox(height: 4),
                Text(
                  '归属资产：${widget.assetName}',
                  style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const ValueKey('doc-form-title'),
                  controller: _titleCtrl,
                  maxLength: 200,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '文档标题 *',
                    hintText: '例如：空调购机发票 / 车辆保修卡',
                    counterText: '',
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '文档类型',
                  style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final t in kAssetDocTypes)
                      ChoiceChip(
                        key: ValueKey('doc-form-type-$t'),
                        label: Text(kAssetDocTypeLabels[t] ?? t),
                        selected: _docType == t,
                        onSelected: _saving
                            ? null
                            : (_) => setState(() => _docType = t),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '可见范围',
                  style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final v in kDocVisibilities)
                      ChoiceChip(
                        key: ValueKey('doc-form-visibility-$v'),
                        label: Text(kDocVisibilityLabels[v] ?? v),
                        selected: _visibility == v,
                        onSelected: _saving
                            ? null
                            : (_) => setState(() => _visibility = v),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('doc-form-url'),
                  controller: _urlCtrl,
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '文件链接（可选）',
                    hintText: 'https://… 或 /uploads/…',
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('doc-form-ocr'),
                  controller: _ocrCtrl,
                  maxLines: 3,
                  maxLength: 10000,
                  decoration: const InputDecoration(
                    labelText: 'OCR 摘要（可选）',
                    hintText: '发票号、金额、购买日期、保修截止日等关键信息',
                    counterText: '',
                  ),
                ),
                if (_formError != null) ...[
                  const SizedBox(height: 8),
                  _FormErrorBox(
                    key: const ValueKey('doc-form-error'),
                    message: _formError!,
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _saving
                            ? null
                            : () => Navigator.of(context).pop(false),
                        child: const Text('取消'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        key: const ValueKey('doc-form-submit'),
                        onPressed: _saving ? null : _submit,
                        child: _saving
                            ? SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: cs.onPrimary,
                                ),
                              )
                            : const Text('保存文档'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 小组件
// ---------------------------------------------------------------------------

class _FormErrorBox extends StatelessWidget {
  const _FormErrorBox({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(kRadiusControl),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline, size: 16, color: cs.onErrorContainer),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 13,
                height: 1.35,
                color: cs.onErrorContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

const ButtonStyle _compactButtonStyle = ButtonStyle(
  visualDensity: VisualDensity.compact,
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  padding: WidgetStatePropertyAll<EdgeInsetsGeometry>(
    EdgeInsets.symmetric(horizontal: 8, vertical: 4),
  ),
  minimumSize: WidgetStatePropertyAll<Size>(Size(0, 32)),
  textStyle: WidgetStatePropertyAll<TextStyle>(
    TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
  ),
);

Widget _pill(
  BuildContext context,
  String text, {
  Key? key,
  required Color fg,
  required Color bg,
}) {
  return Container(
    key: key,
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(10),
    ),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 11.5,
        fontWeight: FontWeight.w600,
        height: 1.3,
        color: fg,
      ),
    ),
  );
}

Widget _kv(BuildContext context, IconData icon, String text, {Key? key}) {
  final cs = Theme.of(context).colorScheme;
  return Row(
    key: key,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.only(top: 1),
        child: Icon(icon, size: 15, color: cs.onSurfaceVariant),
      ),
      const SizedBox(width: 6),
      Expanded(
        child: Text(
          text,
          style: kCaptionStyle.copyWith(
            color: cs.onSurfaceVariant,
            fontSize: 13,
            fontWeight: FontWeight.w400,
          ),
        ),
      ),
    ],
  );
}

Widget _actionButton({
  Key? key,
  required IconData icon,
  required String label,
  required VoidCallback? onPressed,
  Color? color,
}) {
  return TextButton.icon(
    key: key,
    onPressed: onPressed,
    icon: Icon(icon, size: 17),
    label: Text(label),
    style: TextButton.styleFrom(
      foregroundColor: color,
      visualDensity: VisualDensity.compact,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      minimumSize: const Size(0, 34),
      textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
    ),
  );
}

Color _mutedOf(ColorScheme cs) =>
    cs.brightness == Brightness.dark ? kSurfaceMutedDark : kSurfaceMuted;

Color _dividerOf(ColorScheme cs) =>
    cs.brightness == Brightness.dark ? cs.outlineVariant : kDividerLight;
