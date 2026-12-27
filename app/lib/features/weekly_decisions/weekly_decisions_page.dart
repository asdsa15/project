// ignore_for_file: deprecated_member_use
// 说明：根壳（main.dart）与推入的 ActionPage/交接/订阅/周期账/报销页面仍是
// flutter/material；本页必须与它们使用同一套 Material 类型，否则
// Theme / ScaffoldMessenger / MaterialLocalizations 不会互通（已在测试中复现）。
//
// LifeOS 2.8.x E3 · 本周还要决定什么（客户端页面）
// ---------------------------------------------------------------------------
// 路由：根脚手架负责挂载 `WeeklyDecisionsPage(state: appState)`。
//
// 设计要点：
//  - 纯客户端读取服务端已脱敏的决策队列；不自行查询本地数据库、不展示 API 未下发的内容。
//  - 不做 AI 调用、不引入网络库，只走 `AppState.client.requestJson`。
//  - 个人 / 家庭 scope 切换后清空旧数据再加载，防止把个人事项短暂显示在家庭视图下。
//  - 所有写操作立即禁用本页动作按钮（防双击），成功后先本地移除、再以服务端重算结果为准刷新。
//  - done 语义由服务端 `done_meaning`/`source_type` 决定：
//      * todo / task_handoff → 真实完成待办、接受交接；
//      * subscription / recurring_rule / reimbursement / after_sales_item → 仅「知道了」，不改原记录或金额。
//  - snooze 可快捷选 明天 / 3天后 / 下周（09:00）或自定义日期时间；发送明确的 UTC ISO `until`。
//  - ignore 只影响当前自然周，SnackBar 明示下周会重新检查。
// ---------------------------------------------------------------------------
import 'package:flutter/material.dart';

import '../after_sales/after_sales_detail_page.dart';
import '../../pages/action_page.dart';
import '../../pages/handoffs_page.dart';
import '../../pages/life_planner/subscriptions_page.dart';
import '../../pages/recurring_page.dart';
import '../../pages/reimbursements_page.dart';
import '../../services/api_client.dart' show ApiException;
import '../../services/app_state.dart';
import '../../services/finance_service.dart' show FinanceService;
import 'weekly_decisions_models.dart';
import 'weekly_decisions_links.dart';

/// 本周待决定队列页（个人 / 家庭）。
///
/// 构造契约：`WeeklyDecisionsPage({super.key, required this.state})`。
/// [now] 仅用于可选注入时钟（测试/预览），生产不传即用设备当前时间。
class WeeklyDecisionsPage extends StatefulWidget {
  const WeeklyDecisionsPage({super.key, required this.state, this.now});

  /// 应用全局状态，提供带鉴权的 API 客户端。
  final AppState state;

  /// 可选时钟注入，仅用于自定义提醒时间的校验与快捷选项；接口的周归属由服务端时钟决定。
  final DateTime Function()? now;

  @override
  State<WeeklyDecisionsPage> createState() => _WeeklyDecisionsPageState();
}

class _WeeklyDecisionsPageState extends State<WeeklyDecisionsPage> {
  @override
  Widget build(BuildContext context) {
    return _WeeklyDecisionsPanel(
      state: widget.state,
      now: widget.now,
      embedded: false,
    );
  }
}

/// 可嵌入已有周报末尾的「本周还要决定什么」区块（E3）。
///
/// [scope] 固定为该区块唯一请求的作用域：家庭周报用 [WeeklyScope.family]，
/// 个人周报用 [WeeklyScope.personal]；区块内不提供 scope 切换，避免把另一作用域
/// 的内容带到当前页面。默认 [embedded] 为 true：不渲染 Scaffold / AppBar /
/// ListView，而是返回可直接放进现有列表的 Column（由父页面负责滚动）。
///
/// 与 [WeeklyDecisionsPage] 共用同一套加载、提交、稍后提醒、忽略、去原记录逻辑。
class WeeklyDecisionsSection extends StatelessWidget {
  const WeeklyDecisionsSection({
    super.key,
    required this.state,
    required this.scope,
    this.now,
    this.embedded = true,
  });

  final AppState state;

  /// 固定的作用域；本区块只会请求并用该 scope 的数据。
  final WeeklyScope scope;

  /// 可选时钟注入（稍后提醒的快捷时间与校验）；不传用设备当前时间。
  final DateTime Function()? now;

  /// true：嵌入模式（无 Scaffold/ListView）；false：整页模式。
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    return _WeeklyDecisionsPanel(
      state: state,
      now: now,
      lockedScope: scope,
      embedded: embedded,
    );
  }
}

class _WeeklyDecisionsPanel extends StatefulWidget {
  const _WeeklyDecisionsPanel({
    required this.state,
    required this.now,
    this.lockedScope,
    this.embedded = false,
  });

  final AppState state;
  final DateTime Function()? now;

  /// 仅嵌入区块使用：固定 scope（为空时是完整页面，可在个人/家庭间切换）。
  final WeeklyScope? lockedScope;
  final bool embedded;

  @override
  State<_WeeklyDecisionsPanel> createState() => _WeeklyDecisionsPanelState();
}

class _WeeklyDecisionsPanelState extends State<_WeeklyDecisionsPanel> {
  WeeklyScope _scope = WeeklyScope.personal;
  WeeklyDecisionQueue? _queue;
  bool _loading = true;
  String? _error;

  /// 正在提交的事项 id；非空时本页所有动作/scope 切换按钮禁用，防双击重复提交。
  String? _busyItemId;

  /// 请求序号：只接受最新一次加载的响应，避免切换 scope 时旧响应回写。
  int _requestSeq = 0;

  DateTime _now() => widget.now?.call() ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _scope = widget.lockedScope ?? WeeklyScope.personal;
    _load(showSpinner: true);
  }

  @override
  void didUpdateWidget(covariant _WeeklyDecisionsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextScope = widget.lockedScope ?? _scope;
    if (widget.state != oldWidget.state || nextScope != _scope) {
      // 宿主换了 state 或固定作用域：丢弃旧队列再按新 scope 重新请求，
      // 绝不让上一个作用域的内容在重建间隙里显示出来。
      _scope = nextScope;
      _queue = null;
      _error = null;
      _busyItemId = null;
      _load(showSpinner: true);
    }
  }

  String _reportPath(WeeklyScope scope) {
    // 不传 week_start：由服务端按其时钟（北京时间）计算当前周，避免设备时钟偏差把旧周当本周。
    return Uri(
      path: '/api/weekly-decisions/weekly',
      queryParameters: <String, String>{'scope': scope.apiValue},
    ).toString();
  }

  String _actionPath(String itemId) =>
      '/api/weekly-decisions/${Uri.encodeComponent(itemId)}/action';

  Future<void> _load({required bool showSpinner}) async {
    final seq = ++_requestSeq;
    final scope = _scope;
    if (mounted) {
      setState(() {
        if (showSpinner) {
          _loading = true;
          _error = null;
          _queue = null;
        }
      });
    }
    try {
      final json = await widget.state.client.requestJson(
        'GET',
        _reportPath(scope),
      );
      if (!mounted || seq != _requestSeq) return;
      final queue = WeeklyDecisionQueue.fromJson(json);
      if (queue.scope.isNotEmpty && queue.scope != scope.apiValue) {
        // 防御：服务端返回的作用域与本次请求不一致时宁可报错，也不把另一
        // 作用域的内容显示在个人回顾 / 家庭周报里。
        throw StateError('返回的数据作用域与请求不一致');
      }
      setState(() {
        _queue = queue;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || seq != _requestSeq) return;
      if (showSpinner) {
        setState(() {
          _loading = false;
          _error = _describeError(e);
          _queue = null;
        });
      } else {
        // 下拉刷新失败：保留已有内容，仅提示。
        setState(() {
          _loading = false;
        });
        _toast('刷新失败：${_describeError(e)}', error: true);
      }
    }
  }

  void _onScopeChanged(WeeklyScope next) {
    if (widget.lockedScope != null) return;
    if (_busyItemId != null || next == _scope) return;
    setState(() {
      _scope = next;
      _queue = null;
      _error = null;
      _loading = true;
    });
    _load(showSpinner: true);
  }

  Future<void> _handleDone(WeeklyDecisionItem item) async {
    if (_busyItemId != null) return;
    await _performAction(item, 'done');
  }

  Future<void> _handleIgnore(WeeklyDecisionItem item) async {
    if (_busyItemId != null) return;
    await _performAction(item, 'ignore');
  }

  Future<void> _handleSnooze(WeeklyDecisionItem item) async {
    if (_busyItemId != null) return;
    final chosen = await showModalBottomSheet<DateTime>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => _SnoozeSheet(title: item.summary, now: _now),
    );
    if (!mounted || chosen == null) return;
    if (!chosen.isAfter(_now())) {
      _toast('提醒时间必须晚于当前时间，请重新选择', error: true);
      return;
    }
    await _performAction(item, 'snooze', until: chosen);
  }

  Future<void> _performAction(
    WeeklyDecisionItem item,
    String action, {
    DateTime? until,
  }) async {
    if (_busyItemId != null) return;
    setState(() {
      _busyItemId = item.id;
    });
    final body = <String, dynamic>{'action': action};
    if (until != null) body['until'] = until.toUtc().toIso8601String();
    try {
      final result = await widget.state.client.requestJson(
        'POST',
        _actionPath(item.id),
        body: body,
      );
      if (!mounted) return;
      // 先本地移除，避免刷新返回前的窗口里重复点击；随后仍以服务端重算结果为准。
      final current = _queue;
      if (current != null) {
        setState(() {
          _queue = current.withoutItem(item.id);
        });
      }
      _toast(_successText(item, action, result, until));
      await _load(showSpinner: false);
    } catch (e) {
      if (!mounted) return;
      _toast('操作失败：${_describeError(e)}', error: true);
    } finally {
      if (mounted) {
        setState(() {
          _busyItemId = null;
        });
      }
    }
  }

  /// 回到原记录。route_hint / source_type / source_id 先经白名单解析；
  /// 解析失败时卡片不会渲染入口。所有页面均为现有模块页，不执行服务端下发的字符串路由。
  Future<void> _openOriginal(WeeklyDecisionItem item) async {
    if (_busyItemId != null) return;
    final link = resolveWeeklyDecisionLink(item);
    if (link == null) return;
    setState(() {
      _busyItemId = item.id;
    });
    try {
      late final Widget page;
      switch (link.target) {
        case WeeklyDecisionTarget.todos:
          page = ActionPage(
            state: widget.state,
            initialTab: 0,
            highlightId: link.sourceId,
          );
          break;
        case WeeklyDecisionTarget.handoffs:
          page = HandoffsPage(state: widget.state);
          break;
        case WeeklyDecisionTarget.subscriptions:
          page = SubscriptionsPage(state: widget.state);
          break;
        case WeeklyDecisionTarget.recurringRules:
          page = RecurringPage(state: widget.state);
          break;
        case WeeklyDecisionTarget.reimbursementDetail:
          final service = FinanceService.fromState(widget.state);
          final record = await service.get(link.sourceId);
          if (!mounted) return;
          page = ReimbursementDetailPage(
            initial: record,
            state: widget.state,
            service: service,
          );
          break;
        case WeeklyDecisionTarget.afterSalesDetail:
          // 售后条目的 sourceParts 固定为 [case_id, item_id]；打开原单详情并把
          // 条目 id 交给详情页滚动定位/高亮（未知或无权由详情页静默忽略）。
          // 具体归属/权限仍由售后接口按当前成员校验（失败时不展示他人数据）。
          page = AfterSalesDetailPage(
            state: widget.state,
            caseId: link.sourceParts.first,
            focusItemId: link.afterSalesItemId,
          );
          break;
      }
      if (!mounted) return;
      await Navigator.of(context)
          .push(MaterialPageRoute<void>(builder: (_) => page));
      // 回来时原记录可能已被处理（完成待办、接受交接等），以服务端重算结果为准刷新；
      // 刷新完成前保持 busy，避免对旧卡片重复提交。
      if (mounted) await _load(showSpinner: false);
    } catch (e) {
      if (!mounted) return;
      _toast('打开原记录失败：${_describeError(e)}', error: true);
    } finally {
      if (mounted) {
        setState(() {
          _busyItemId = null;
        });
      }
    }
  }

  String _successText(
    WeeklyDecisionItem item,
    String action,
    Map<String, dynamic> result,
    DateTime? until,
  ) {
    switch (action) {
      case 'done':
        if (item.sourceType == 'todo') {
          return result['already_done'] == true
              ? '该待办此前已完成'
              : '已完成待办，原记录已同步标记完成';
        }
        if (item.sourceType == 'task_handoff') {
          return '已接受交接，原交接记录已更新';
        }
        return '已标记为知道了，不会修改账单或退款原记录';
      case 'snooze':
        final raw = result['until'];
        final when = until ?? (raw is String ? DateTime.tryParse(raw) : null);
        return when == null
            ? '已稍后提醒'
            : '已稍后提醒：${_formatLocalDateTime(when)} 后重新出现';
      case 'ignore':
        return '本周内不再显示，下周一会重新检查';
      default:
        return '已处理';
    }
  }

  String _describeError(Object error) {
    if (error is ApiException) {
      final message = error.message.trim();
      return message.isNotEmpty ? message : '请求失败（${error.statusCode}）';
    }
    final raw = error.toString();
    const prefix = 'Exception: ';
    if (raw.startsWith(prefix) && raw.length > prefix.length) {
      return raw.substring(prefix.length);
    }
    return raw.isEmpty ? '未知错误' : raw;
  }

  void _toast(String message, {bool error = false}) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final cs = Theme.of(context).colorScheme;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          backgroundColor: error ? cs.error : null,
          duration: Duration(seconds: error ? 4 : 3),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.embedded) return _buildEmbedded(context);
    return _buildFullPage(context);
  }

  // ---- 整页模式（既有 WeeklyDecisionsPage） ---------------------------------

  Widget _buildFullPage(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: cs.surfaceContainerLowest,
      appBar: AppBar(
        title: const Text('本周决定'),
        backgroundColor: cs.surfaceContainerLowest,
        surfaceTintColor: Colors.transparent,
        actions: [
          IconButton(
            key: const ValueKey('wd-refresh'),
            tooltip: '刷新',
            onPressed: (_busyItemId == null && !_loading)
                ? () => _load(showSpinner: true)
                : null,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: _buildFullBody(context),
          ),
        ),
      ),
    );
  }

  Widget _buildFullBody(BuildContext context) {
    if (_queue == null) {
      if (_error != null) {
        return _ErrorView(
          message: _error!,
          onRetry: () => _load(showSpinner: true),
        );
      }
      return const _LoadingView();
    }
    final queue = _queue!;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final busy = _busyItemId;
    return RefreshIndicator(
      onRefresh: () => _load(showSpinner: false),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 40),
        children: [
          _ScopeSwitcher(
            scope: _scope,
            enabled: busy == null,
            onChanged: _onScopeChanged,
          ),
          const SizedBox(height: 14),
          _WeeklyHeader(queue: queue, scope: _scope),
          const SizedBox(height: 16),
          if (queue.items.isEmpty)
            _EmptyState(scope: _scope)
          else ...[
            _SectionTitle(
              title: '需要你决定',
              trailing: queue.visibleCount > queue.items.length
                  ? '共 ${queue.visibleCount} 件 · 先看 ${queue.items.length} 件'
                  : '按优先级排序',
            ),
            const SizedBox(height: 10),
            for (var i = 0; i < queue.items.length; i++) ...[
              _DecisionCard(
                item: queue.items[i],
                index: i,
                busyItemId: busy,
                onDone: () => _handleDone(queue.items[i]),
                onSnooze: () => _handleSnooze(queue.items[i]),
                onIgnore: () => _handleIgnore(queue.items[i]),
                onOpenOriginal: () => _openOriginal(queue.items[i]),
              ),
              const SizedBox(height: 12),
            ],
          ],
          if (queue.familyCounts != null) ...[
            const SizedBox(height: 4),
            _FamilyCountsCard(counts: queue.familyCounts!),
            const SizedBox(height: 14),
          ],
          Text(
            '按交接等待、逾期与到期时间自动排序；不调用 AI，也不会读取 API 未下发的数据。',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  // ---- 嵌入模式（家庭周报 / 个人周报末尾区块） -------------------------------

  Widget _buildEmbedded(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final queue = _queue;
    return Column(
      key: const ValueKey('wd-section-root'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.event_note_rounded, size: 18, color: cs.primary),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '本周还要决定什么',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            const SizedBox(width: 8),
            _Pill(label: '${_scope.label} · 周报'),
          ],
        ),
        const SizedBox(height: 12),
        if (queue == null)
          if (_error != null)
            _ErrorView(
              message: _error!,
              onRetry: () => _load(showSpinner: true),
              compact: true,
            )
          else
            const _LoadingView(compact: true)
        else
          ..._buildEmbeddedContent(context, queue),
      ],
    );
  }

  List<Widget> _buildEmbeddedContent(
    BuildContext context,
    WeeklyDecisionQueue queue,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final busy = _busyItemId;
    final children = <Widget>[];
    if (queue.items.isEmpty) {
      // 空队列保持安静：只留一句「本周没有需要你决定的事」，不放动作按钮，
      // 也不触发任何推送或额外请求。
      children.add(_EmptyState(scope: _scope, compact: true));
      return children;
    }
    if (queue.visibleCount > queue.items.length) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Text(
            '共 ${queue.visibleCount} 件待决定，先看最重要的 ${queue.items.length} 件。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.35,
            ),
          ),
        ),
      );
    }
    for (var i = 0; i < queue.items.length; i++) {
      children.add(
        _DecisionCard(
          item: queue.items[i],
          index: i,
          busyItemId: busy,
          onDone: () => _handleDone(queue.items[i]),
          onSnooze: () => _handleSnooze(queue.items[i]),
          onIgnore: () => _handleIgnore(queue.items[i]),
          onOpenOriginal: () => _openOriginal(queue.items[i]),
        ),
      );
      children.add(const SizedBox(height: 12));
    }
    // 家庭聚合计数只属于家庭周报；个人回顾即使收到也不展示。
    if (_scope == WeeklyScope.family && queue.familyCounts != null) {
      children.add(_FamilyCountsCard(counts: queue.familyCounts!));
      children.add(const SizedBox(height: 12));
    }
    children.add(
      Text(
        '按交接等待、逾期与到期时间自动排序；不调用 AI，也不会读取 API 未下发的数据。',
        textAlign: TextAlign.center,
        style: theme.textTheme.bodySmall?.copyWith(
          color: cs.onSurfaceVariant,
          height: 1.4,
        ),
      ),
    );
    return children;
  }
}

// ---------------------------------------------------------------------------
// 顶部：scope 切换 + 周报头
// ---------------------------------------------------------------------------

class _ScopeSwitcher extends StatelessWidget {
  const _ScopeSwitcher({
    required this.scope,
    required this.enabled,
    required this.onChanged,
  });

  final WeeklyScope scope;
  final bool enabled;
  final ValueChanged<WeeklyScope> onChanged;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      child: SegmentedButton<WeeklyScope>(
        segments: const <ButtonSegment<WeeklyScope>>[
          ButtonSegment<WeeklyScope>(
            value: WeeklyScope.personal,
            icon: Icon(Icons.person_outline_rounded),
            label: Text('个人', key: ValueKey('wd-scope-personal')),
          ),
          ButtonSegment<WeeklyScope>(
            value: WeeklyScope.family,
            icon: Icon(Icons.family_restroom_rounded),
            label: Text('家庭', key: ValueKey('wd-scope-family')),
          ),
        ],
        selected: <WeeklyScope>{scope},
        showSelectedIcon: false,
        onSelectionChanged: enabled
            ? (values) {
                if (values.isNotEmpty) onChanged(values.first);
              }
            : null,
      ),
    );
  }
}

class _WeeklyHeader extends StatelessWidget {
  const _WeeklyHeader({required this.queue, required this.scope});

  final WeeklyDecisionQueue queue;
  final WeeklyScope scope;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final weekRange = (queue.weekStart.isNotEmpty || queue.weekEnd.isNotEmpty)
        ? '${queue.weekStart} 至 ${queue.weekEnd}'
        : '';
    final visible = queue.visibleCount;
    final subtitle = queue.items.isEmpty
        ? '这周没有需要你拍板的事。'
        : (visible > queue.items.length
              ? '共 $visible 件待决定，先看最重要的 ${queue.items.length} 件。'
              : '共 $visible 件待决定，按优先级排好了。');
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(24),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[cs.primaryContainer, cs.surfaceContainerLow],
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: cs.primary,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.event_note_rounded,
                  size: 17,
                  color: cs.onPrimary,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '本周还要决定什么',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: cs.onPrimaryContainer,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _Pill(label: '${scope.label} · 周报'),
            ],
          ),
          if (weekRange.isNotEmpty) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Icon(
                  Icons.date_range_rounded,
                  size: 16,
                  color: cs.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    weekRange,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Text(
            subtitle,
            style: theme.textTheme.bodyLarge?.copyWith(
              color: cs.onSurface,
              fontWeight: FontWeight.w700,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '「为什么出现」由规则生成，不依赖 AI；处理完会自动刷新。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: cs.surface.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: cs.onSurfaceVariant, fontWeight: FontWeight.w700),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.title, required this.trailing});

  final String title;
  final String trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Icon(Icons.bolt_rounded, size: 18, color: theme.colorScheme.primary),
        const SizedBox(width: 6),
        Text(
          title,
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            trailing,
            textAlign: TextAlign.right,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 优先级卡片
// ---------------------------------------------------------------------------

class _DecisionCard extends StatelessWidget {
  const _DecisionCard({
    required this.item,
    required this.index,
    required this.busyItemId,
    required this.onDone,
    required this.onSnooze,
    required this.onIgnore,
    required this.onOpenOriginal,
  });

  final WeeklyDecisionItem item;
  final int index;
  final String? busyItemId;
  final VoidCallback onDone;
  final VoidCallback onSnooze;
  final VoidCallback onIgnore;
  final VoidCallback onOpenOriginal;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final accent = _kindAccent(item.kind, cs);
    final anyBusy = busyItemId != null;
    final busy = busyItemId == item.id;
    final showDone = item.canDone;
    final showSnooze = item.canSnooze;
    final showIgnore = item.canIgnore;
    final showRealDoneNote = showDone && !item.isAcknowledgeOnly;
    final showAckNote = showDone && item.isAcknowledgeOnly;
    final recordLink = resolveWeeklyDecisionLink(item);

    return Container(
      key: ValueKey('wd-card-${item.id}'),
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
      decoration: BoxDecoration(
        color: Color.alphaBlend(
          accent.withValues(alpha: isDark ? 0.16 : 0.06),
          cs.surfaceContainerLow,
        ),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.55)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: isDark ? 0.30 : 0.16),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(_kindIcon(item.kind), color: accent, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            _kindLabel(item),
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: accent,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '#${index + 1}',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: cs.onSurfaceVariant,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      _whenLine(item),
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              if (busy) ...[
                const SizedBox(width: 10),
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2.2),
                ),
              ] else if (recordLink != null) ...[
                const SizedBox(width: 8),
                Tooltip(
                  message: weeklyDecisionOpenTooltip(recordLink),
                  child: TextButton.icon(
                    key: ValueKey('wd-open-${item.id}'),
                    onPressed: anyBusy ? null : onOpenOriginal,
                    iconAlignment: IconAlignment.end,
                    icon: const Icon(Icons.chevron_right_rounded, size: 18),
                    label: const Text('去原记录'),
                    style: TextButton.styleFrom(
                      foregroundColor: accent,
                      visualDensity: VisualDensity.compact,
                      minimumSize: const Size(0, 36),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 12),
          Text(
            item.summary,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
              height: 1.3,
            ),
          ),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: cs.surface.withValues(alpha: isDark ? 0.55 : 0.78),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.help_outline_rounded,
                  size: 16,
                  color: cs.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '为什么出现：${_whyLine(item)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (showAckNote) ...[
            const SizedBox(height: 8),
            _NoteLine(icon: Icons.info_outline_rounded, text: _ackNote(item)),
          ] else if (showRealDoneNote) ...[
            const SizedBox(height: 8),
            _NoteLine(icon: Icons.sync_rounded, text: _realDoneNote(item)),
          ],
          if (!item.actionable && item.kind == 'handoff') ...[
            const SizedBox(height: 8),
            const _NoteLine(
              icon: Icons.group_outlined,
              text: '这项交接指派给了另一位家庭成员、目前尚未被接受；你可以稍后提醒或本周忽略。',
            ),
          ],
          if (showDone || showSnooze || showIgnore) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (showDone)
                  FilledButton.icon(
                    key: ValueKey('wd-done-${item.id}'),
                    onPressed: anyBusy ? null : onDone,
                    icon: Icon(_doneIcon(item), size: 18),
                    label: Text(_doneLabel(item)),
                  ),
                if (showSnooze)
                  OutlinedButton.icon(
                    key: ValueKey('wd-snooze-${item.id}'),
                    onPressed: anyBusy ? null : onSnooze,
                    icon: const Icon(Icons.snooze_rounded, size: 18),
                    label: const Text('稍后提醒'),
                  ),
                if (showIgnore)
                  TextButton.icon(
                    key: ValueKey('wd-ignore-${item.id}'),
                    onPressed: anyBusy ? null : onIgnore,
                    icon: const Icon(Icons.visibility_off_outlined, size: 18),
                    label: const Text('本周忽略'),
                    style: TextButton.styleFrom(
                      foregroundColor: cs.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _NoteLine extends StatelessWidget {
  const _NoteLine({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 15, color: cs.onSurfaceVariant),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            text,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.35,
            ),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 家庭共享计数
// ---------------------------------------------------------------------------

class _FamilyCountsCard extends StatelessWidget {
  const _FamilyCountsCard({required this.counts});

  final FamilyDecisionCounts counts;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.family_restroom_rounded, size: 18, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '家庭共享概况',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              _Pill(label: '共 ${counts.total} 件'),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _CountTile(
                  value: counts.waitingHandoffs,
                  label: '待接手交接',
                  icon: Icons.swap_horiz_rounded,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _CountTile(
                  value: counts.overdueSharedTodos,
                  label: '逾期共享待办',
                  icon: Icons.event_busy_outlined,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _CountTile(
                  value: counts.upcomingSubscriptions,
                  label: '7 天内续费',
                  icon: Icons.autorenew_rounded,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            counts.isEmpty
                ? '全家目前没有共享的待决定事项。只统计共享内容，不含任何人的私密事项。'
                : '仅统计共享内容，不含任何人的私密待办、报销或周期账。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.35,
            ),
          ),
        ],
      ),
    );
  }
}

class _CountTile extends StatelessWidget {
  const _CountTile({
    required this.value,
    required this.label,
    required this.icon,
  });

  final int value;
  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(
          alpha: theme.brightness == Brightness.dark ? 0.45 : 0.65,
        ),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 15, color: cs.primary),
              const SizedBox(width: 4),
              Text(
                '$value',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            label,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.2,
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 空态 / 加载 / 错误
// ---------------------------------------------------------------------------

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.scope, this.compact = false});

  final WeeklyScope scope;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      width: double.infinity,
      padding: compact
          ? const EdgeInsets.fromLTRB(14, 16, 14, 16)
          : const EdgeInsets.fromLTRB(20, 34, 20, 34),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(compact ? 18 : 24),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
      ),
      child: Column(
        children: [
          Container(
            width: compact ? 36 : 56,
            height: compact ? 36 : 56,
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.check_rounded,
              size: compact ? 20 : 30,
              color: cs.onPrimaryContainer,
            ),
          ),
          SizedBox(height: compact ? 8 : 14),
          Text(
            '本周没有需要决定的事',
            textAlign: TextAlign.center,
            style:
                (compact
                        ? theme.textTheme.titleSmall
                        : theme.textTheme.titleMedium)
                    ?.copyWith(fontWeight: FontWeight.w800),
          ),
          if (!compact) ...[
            const SizedBox(height: 8),
            Text(
              scope == WeeklyScope.family
                  ? '家里目前没有等待接手的交接、逾期的共享待办或 7 天内续费的订阅。'
                  : '没有等待接手的交接、逾期待办、待到账退款、周期扣款或 7 天内续费的订阅。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _LoadingView extends StatelessWidget {
  const _LoadingView({this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (compact) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2.2),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                '正在整理本周需要决定的事…',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 28,
              height: 28,
              child: CircularProgressIndicator(strokeWidth: 2.6),
            ),
            const SizedBox(height: 14),
            Text(
              '正在整理本周需要决定的事…',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({
    required this.message,
    required this.onRetry,
    this.compact = false,
  });

  final String message;
  final VoidCallback onRetry;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    if (compact) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.cloud_off_rounded, size: 18, color: cs.error),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '没能加载本周决定',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              message,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 8),
            TextButton.icon(
              key: const ValueKey('wd-retry'),
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重新加载'),
            ),
          ],
        ),
      );
    }
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(
                color: cs.errorContainer,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.cloud_off_rounded,
                size: 28,
                color: cs.onErrorContainer,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              '没能加载本周决定',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              key: const ValueKey('wd-retry'),
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重新加载'),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 稍后提醒底部弹层
// ---------------------------------------------------------------------------

class _SnoozeSheet extends StatefulWidget {
  const _SnoozeSheet({required this.title, required this.now});

  final String title;
  final DateTime Function() now;

  @override
  State<_SnoozeSheet> createState() => _SnoozeSheetState();
}

class _SnoozeSheetState extends State<_SnoozeSheet> {
  String? _error;

  void _pick(DateTime value) {
    Navigator.of(context).pop(value);
  }

  Future<void> _pickCustom() async {
    final now = widget.now();
    final today = DateTime(now.year, now.month, now.day);
    final pickedDate = await showDatePicker(
      context: context,
      initialDate: today.add(const Duration(days: 1)),
      firstDate: today,
      lastDate: today.add(const Duration(days: 180)),
      helpText: '选择提醒日期',
      cancelText: '取消',
      confirmText: '下一步',
    );
    if (!mounted || pickedDate == null) return;
    final pickedTime = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 9, minute: 0),
      helpText: '选择提醒时间',
      cancelText: '取消',
      confirmText: '确定',
    );
    if (!mounted || pickedTime == null) return;
    final chosen = DateTime(
      pickedDate.year,
      pickedDate.month,
      pickedDate.day,
      pickedTime.hour,
      pickedTime.minute,
    );
    if (!chosen.isAfter(widget.now())) {
      setState(() {
        _error = '提醒时间必须晚于当前时间，请重新选择。';
      });
      return;
    }
    Navigator.of(context).pop(chosen);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final now = widget.now();
    const options = <QuickSnooze>[
      QuickSnooze.tomorrow,
      QuickSnooze.threeDays,
      QuickSnooze.nextWeek,
    ];
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        4,
        20,
        20 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '稍后提醒',
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '“${widget.title}”',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.35,
              ),
            ),
            const SizedBox(height: 18),
            Text(
              '什么时候再提醒你？',
              style: theme.textTheme.labelLarge?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                for (var i = 0; i < options.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  Expanded(
                    child: _QuickOptionButton(
                      option: options[i],
                      now: now,
                      onTap: () =>
                          _pick(quickSnoozeUntil(options[i], now: now)),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const ValueKey('wd-snooze-custom'),
              onPressed: _pickCustom,
              icon: const Icon(Icons.calendar_month_rounded, size: 18),
              label: const Text('自定义日期和时间'),
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(
                  vertical: 14,
                  horizontal: 12,
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.error,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Text(
              '到时间后会重新出现在队列里；只是提醒，不会修改账单、退款或待办原记录。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _QuickOptionButton extends StatelessWidget {
  const _QuickOptionButton({
    required this.option,
    required this.now,
    required this.onTap,
  });

  final QuickSnooze option;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final until = quickSnoozeUntil(option, now: now).toLocal();
    return OutlinedButton(
      key: ValueKey('wd-snooze-${option.name}'),
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            option.label,
            style: theme.textTheme.labelLarge?.copyWith(
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '${until.month}-${_two(until.day)} ${_two(until.hour)}:${_two(until.minute)}',
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 展示文案与图标（全部基于服务端下发的 kind / source_type，不臆造信息）
// ---------------------------------------------------------------------------

String _two(int n) => n.toString().padLeft(2, '0');

String _formatLocalDateTime(DateTime value) {
  final local = value.toLocal();
  return '${local.month}月${local.day}日 ${_two(local.hour)}:${_two(local.minute)}';
}

Color _kindAccent(String kind, ColorScheme cs) {
  return switch (kind) {
    'handoff' => const Color(0xFFB8623F), // 暖陶土：交接
    'todo' => const Color(0xFFC25B52), // 珊瑚：逾期
    'refund' => const Color(0xFF6B927A), // 鼠尾草绿：退款
    'renewal' => const Color(0xFF7A91AC), // 雾蓝：续费
    _ => cs.primary,
  };
}

IconData _kindIcon(String kind) {
  return switch (kind) {
    'handoff' => Icons.swap_horiz_rounded,
    'todo' => Icons.event_busy_outlined,
    'refund' => Icons.receipt_long_outlined,
    'renewal' => Icons.autorenew_rounded,
    _ => Icons.push_pin_outlined,
  };
}

String _kindLabel(WeeklyDecisionItem item) {
  // 来源决定文案：只有 reimbursement 才是「报销」；售后条目是「售后退款」；
  // 未来不认识的来源（即便 kind=refund）不冒充报销，退回到中性标签。
  if (item.kind == 'refund') {
    return switch (item.sourceType) {
      'reimbursement' => '报销',
      'after_sales_item' => '售后退款',
      _ => '待决定',
    };
  }
  return switch (item.kind) {
    'handoff' => '交接',
    'todo' => '逾期待办',
    'renewal' => '续费',
    _ => '待决定',
  };
}

String _whenLine(WeeklyDecisionItem item) {
  final due = item.due;
  final when = item.when;
  switch (item.kind) {
    case 'handoff':
      if (due != null) return '截止 $due';
      if (when != null) return '发起于 $when';
      return '等待接手';
    case 'todo':
      final date = due ?? when;
      return date == null ? '已逾期' : '截止 $date';
    case 'refund':
      if (item.sourceType == 'after_sales_item') {
        // 售后期限未知时服务端 due=null，这里明确显示未知，不臆造到账日。
        return due == null ? '退款期限未知' : '退款期限 $due';
      }
      if (due != null) return '预计到账 $due';
      if (when != null) return '待到账 $when';
      return '待到账';
    case 'renewal':
      final date = due ?? when;
      final prefix = item.sourceType == 'recurring_rule' ? '触发日' : '续费日';
      return date == null ? prefix : '$prefix $date';
    default:
      final date = due ?? when;
      return date == null ? '本周' : '日期 $date';
  }
}

String _whyLine(WeeklyDecisionItem item) {
  switch (item.kind) {
    case 'handoff':
      return item.actionable ? '有人把这件事交接给你，还在等你接受。' : '这项交接还没有被接受，正在等接手人处理。';
    case 'todo':
      return '这件事已超过截止日期，仍未完成。';
    case 'refund':
      if (item.sourceType == 'reimbursement') return '这笔报销还没有结清到账。';
      if (item.sourceType == 'after_sales_item') return '这笔售后退货退款还没有全部到账。';
      return '本周需要你确认的事项。';
    case 'renewal':
      if (item.sourceType == 'recurring_rule') return '这条周期记账规则将在 7 天内触发。';
      return '这个订阅将在 7 天内到期续费。';
    default:
      return '本周需要你确认的事项。';
  }
}

String _doneLabel(WeeklyDecisionItem item) {
  if (item.isAcknowledgeOnly) return '知道了';
  if (item.sourceType == 'task_handoff') return '接受交接';
  return '完成待办';
}

IconData _doneIcon(WeeklyDecisionItem item) {
  if (item.isAcknowledgeOnly) return Icons.check_rounded;
  if (item.sourceType == 'task_handoff') return Icons.swap_horiz_rounded;
  return Icons.task_alt_rounded;
}

String _ackNote(WeeklyDecisionItem item) {
  switch (item.sourceType) {
    case 'subscription':
      return '「知道了」只会把这条提醒标记为已处理，不会修改订阅、账单或扣款状态。';
    case 'recurring_rule':
      return '「知道了」只会把这条提醒标记为已处理，不会修改周期记账规则，也不会生成账单。';
    case 'reimbursement':
      return '「知道了」只会把这条提醒标记为已处理，不会修改退款/报销原记录或金额。';
    case 'after_sales_item':
      return '「知道了」只会把这条提醒标记为已处理，不会修改售后单、退款记录或金额。';
    default:
      return '「知道了」只会把这条提醒标记为已处理，不会修改账单或退款原记录。';
  }
}

String _realDoneNote(WeeklyDecisionItem item) {
  if (item.sourceType == 'task_handoff') {
    return '接受后会把原交接记录标记为已接受，并生成接受回执。';
  }
  return '完成后会把原待办标记为已完成，原记录同步更新。';
}
