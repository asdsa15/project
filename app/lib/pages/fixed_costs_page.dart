import 'package:flutter/material.dart';

import '../services/api_client.dart';
import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/reconcile_merge.dart' show parseYuanToCents;

/// 固定开销预告（v1.7）：默认未来 30 天，可切换 14/30/60 天。
///
/// 无参即可构造（`const FixedCostsPage()`）；测试或嵌入时可注入 [client] / [state]。
class FixedCostsPage extends StatefulWidget {
  final LifeOsApiClient? client;
  final AppState? state;

  const FixedCostsPage({super.key, this.client, this.state});

  @override
  State<FixedCostsPage> createState() => _FixedCostsPageState();
}

const List<int> _kFixedCostRanges = <int>[14, 30, 60];

String _fs(dynamic v) => v == null ? '' : v.toString().trim();

double _toDouble(dynamic v) {
  if (v is num) return v.toDouble();
  if (v == null) return 0;
  return double.tryParse(v.toString().trim()) ?? 0;
}

int _toInt(dynamic v) {
  if (v is num) return v.toInt();
  if (v == null) return 0;
  return int.tryParse(v.toString().trim()) ?? 0;
}

/// 金额千分位 + 两位小数。
String formatFixedCostYuan(num value) {
  final v = value.toDouble();
  final neg = v < -0.004999;
  final fixed = v.abs().toStringAsFixed(2);
  final parts = fixed.split('.');
  final intPart = parts.first;
  final buf = StringBuffer();
  for (var i = 0; i < intPart.length; i++) {
    if (i > 0 && (intPart.length - i) % 3 == 0) buf.write(',');
    buf.write(intPart[i]);
  }
  final decimals = parts.length > 1 ? parts[1] : '00';
  return '${neg ? '-' : ''}${buf.toString()}.$decimals';
}

String _fixedCostErrorText(ApiException e) {
  final msg = e.message.trim();
  if (e.statusCode == 401 || e.statusCode == 403) {
    return '没有权限查看固定开销，请检查登录状态';
  }
  if (msg.isNotEmpty && msg != (e.code ?? '')) return msg;
  return '服务暂不可用（${e.statusCode}），请稍后重试';
}

class _FixedCostItem {
  final String id;
  final String title;
  final String kind;
  final double amount;
  final String dueDate;
  final String status;

  /// 规则默认金额（元）；旧服务端可能没有该字段。
  final double? baseAmount;

  /// 本期是否被「跳过一次」。
  final bool skipped;

  /// 调整版本（乐观锁）：0 表示从未调整。
  final int adjustmentVersion;

  /// 服务端提示疑似与另一条固定开销是同一笔扣款（仅提示，不自动合并）。
  final bool possibleDuplicate;
  final List<String> possibleDuplicates;

  const _FixedCostItem({
    required this.id,
    required this.title,
    required this.kind,
    required this.amount,
    required this.dueDate,
    required this.status,
    this.baseAmount,
    this.skipped = false,
    this.adjustmentVersion = 0,
    this.possibleDuplicate = false,
    this.possibleDuplicates = const <String>[],
  });
}

class _FixedCostsPageState extends State<FixedCostsPage> {
  late LifeOsApiClient _client;
  int _days = 30;
  Map<String, dynamic>? _data;
  bool _loading = true;
  String? _error;
  int _requestSeq = 0;
  int _idemSeq = 0;

  /// 正在调整中的条目（防重复点击）。
  final Set<String> _busy = <String>{};

  @override
  void initState() {
    super.initState();
    final state = widget.state ?? AppState.activeInstance;
    _client =
        widget.client ??
        state?.client ??
        LifeOsApiClient(baseUrl: '', apiKey: '');
    _fetch(initial: true);
  }

  Future<void> _fetch({
    bool initial = false,
    bool silent = false,
    bool tolerant = false,
  }) async {
    final seq = ++_requestSeq;
    final days = _days;
    if (!initial && !silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final res = await _client.getFixedCostsUpcoming(days: days);
      if (!mounted || seq != _requestSeq || days != _days) return;
      setState(() {
        _data = res;
        _loading = false;
        _error = null;
      });
    } on ApiException catch (e) {
      if (!mounted || seq != _requestSeq || days != _days) return;
      if (tolerant && _data != null) return;
      setState(() {
        _loading = false;
        _error = _fixedCostErrorText(e);
      });
    } catch (_) {
      if (!mounted || seq != _requestSeq || days != _days) return;
      if (tolerant && _data != null) return;
      setState(() {
        _loading = false;
        _error = '加载失败，请检查网络后重试';
      });
    }
  }

  void _selectDays(int days) {
    if (_days == days) return;
    setState(() {
      _days = days;
      _loading = true;
      _error = null;
    });
    _fetch(initial: true);
  }

  List<_FixedCostItem> _items() {
    final raw = _data?['items'];
    if (raw is! List) return const <_FixedCostItem>[];
    final out = <_FixedCostItem>[];
    for (final e in raw) {
      if (e is! Map) continue;
      final m = Map<String, dynamic>.from(e);
      final due = _fs(m['due_date']);
      final title = _fs(m['title']);
      final key = _fs(m['key'] ?? m['source_id'] ?? m['id']);
      final fallbackId = '$title|${m['kind'] ?? m['source'] ?? ''}|$due|${m['amount'] ?? ''}';
      final rawStatus = _fs(m['status']);
      final status = rawStatus.isEmpty ? 'expected' : rawStatus;
      final dupRaw = m['possible_duplicates'];
      final dups = <String>[
        if (dupRaw is List)
          for (final d in dupRaw)
            if (_fs(d).isNotEmpty) _fs(d),
      ];
      out.add(
        _FixedCostItem(
          id: key.isNotEmpty ? key : fallbackId,
          title: title.isEmpty ? '未命名固定开销' : title,
          kind: _fs(m['kind'] ?? m['source']),
          amount: _toDouble(m['amount']),
          dueDate: due,
          status: status,
          baseAmount: m['base_amount'] == null ? null : _toDouble(m['base_amount']),
          skipped: m['skipped'] == true || status == 'skipped',
          adjustmentVersion: _toInt(m['adjustment_version']),
          possibleDuplicate: m['possible_duplicate'] == true || dups.isNotEmpty,
          possibleDuplicates: dups,
        ),
      );
    }
    out.sort((a, b) {
      final d = a.dueDate.compareTo(b.dueDate);
      if (d != 0) return d;
      return a.title.compareTo(b.title);
    });
    return out;
  }

  double _summaryExpected(List<_FixedCostItem> items) {
    final s = _data?['summary'];
    if (s is Map && s['expected_total'] != null) {
      return _toDouble(s['expected_total']);
    }
    return items
        .where((i) => i.status == 'expected')
        .fold<double>(0, (a, b) => a + b.amount);
  }

  double _summaryCharged(List<_FixedCostItem> items) {
    final s = _data?['summary'];
    if (s is Map && s['charged_total'] != null) {
      return _toDouble(s['charged_total']);
    }
    return items
        .where((i) => i.status == 'charged')
        .fold<double>(0, (a, b) => a + b.amount);
  }

  int _summaryOverdueCount(List<_FixedCostItem> items) {
    final s = _data?['summary'];
    if (s is Map && s['overdue_count'] != null) {
      return _toInt(s['overdue_count']);
    }
    return items.where((i) => i.status == 'overdue').length;
  }

  /// 到期日的友好标签。
  ///
  /// [overdue] 为 true（条目状态是 overdue）时，昨天到期的显示「逾期 1 天」
  /// 而不是「昨天」；没有逾期语义的历史日期才显示「昨天」。
  String _relativeDay(String dueDate, {bool overdue = false}) {
    final raw = dueDate.trim();
    final d = DateTime.tryParse(raw.length >= 10 ? raw.substring(0, 10) : raw);
    if (d == null) return '';
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final due = DateTime(d.year, d.month, d.day);
    final diff = due.difference(today).inDays;
    if (diff == 0) return '今天';
    if (diff == 1) return '明天';
    if (diff == -1) return overdue ? '逾期 1 天' : '昨天';
    if (diff < -1) return '逾期 ${-diff} 天';
    return '还有 $diff 天';
  }

  String _kindLabel(String kind) {
    switch (kind) {
      case 'subscription':
        return '订阅';
      case 'recurring':
        return '周期记账';
      default:
        return kind.isEmpty ? '固定开销' : kind;
    }
  }

  String _statusLabel(String status) {
    switch (status) {
      case 'charged':
        return '已扣';
      case 'skipped':
        return '已跳过本次';
      case 'overdue':
        return '逾期待核对';
      case 'expected':
      default:
        return '预计';
    }
  }

  Color _statusColor(ColorScheme cs, String status) {
    switch (status) {
      case 'charged':
        return kSuccess;
      case 'skipped':
        return cs.outline;
      case 'overdue':
        return kDanger;
      case 'expected':
      default:
        return cs.primary;
    }
  }

  int _summarySkippedCount() {
    final s = _data?['summary'];
    if (s is Map) return _toInt(s['skipped_count']);
    return 0;
  }

  double _summarySkippedTotal() {
    final s = _data?['summary'];
    if (s is Map) return _toDouble(s['skipped_total']);
    return 0;
  }

  List<String> _duplicateGroupMessages() {
    final raw = _data?['duplicate_groups'];
    if (raw is! List) return const <String>[];
    final out = <String>[];
    for (final g in raw) {
      if (g is! Map) continue;
      final msg = _fs(g['message']);
      final due = _fs(g['due_date']);
      final text = msg.isNotEmpty
          ? msg
          : (due.isNotEmpty ? '$due 有金额相同或标题相近的固定开销，请核对是否为同一笔扣款' : '有金额相同或标题相近的固定开销，请核对是否为同一笔扣款');
      if (!out.contains(text)) out.add(text);
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final items = _items();
    final expectedTotal = _summaryExpected(items);
    final chargedTotal = _summaryCharged(items);
    final overdueCount = _summaryOverdueCount(items);

    final Widget content;
    if (_loading) {
      content = SizedBox(
        height: 360,
        child: Center(
          child: Column(
            key: const Key('fixed_costs_loading'),
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 14),
              Text(
                '正在汇总未来 $_days 天的固定开销…',
                style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      );
    } else if (_error != null) {
      content = SizedBox(
        height: 360,
        child: Center(
          child: Column(
            key: const Key('fixed_costs_error'),
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_outlined, size: 56, color: cs.outlineVariant),
              const SizedBox(height: 12),
              Text('固定开销加载失败', style: tt.titleMedium),
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                key: const Key('fixed_costs_retry_button'),
                onPressed: _loading ? null : () => _fetch(),
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    } else if (items.isEmpty) {
      content = SizedBox(
        height: 320,
        child: Center(
          child: Column(
            key: const Key('fixed_costs_empty'),
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 96,
                height: 96,
                decoration: BoxDecoration(
                  color: cs.primaryContainer.withValues(alpha: 0.55),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.event_repeat_outlined,
                  size: 48,
                  color: cs.onPrimaryContainer,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                '未来 $_days 天没有固定开销',
                style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Text(
                '订阅和周期记账的固定支出会自动出现在这里',
                textAlign: TextAlign.center,
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      );
    } else {
      final grouped = <String, List<_FixedCostItem>>{};
      for (final item in items) {
        grouped.putIfAbsent(item.dueDate, () => <_FixedCostItem>[]).add(item);
      }
      final dates = grouped.keys.toList()..sort();
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final date in dates) ...[
            _dateHeader(context, date, grouped[date]!),
            for (final item in grouped[date]!) _itemCard(context, item),
          ],
        ],
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('固定开销'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _loading ? null : () => _fetch(silent: true),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => _fetch(silent: true),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.fromLTRB(
            16,
            8,
            16,
            32 + MediaQuery.paddingOf(context).bottom,
          ),
          children: [
            SegmentedButton<int>(
              key: const Key('fixed_costs_ranges'),
              segments: [
                for (final d in _kFixedCostRanges)
                  ButtonSegment<int>(
                    value: d,
                    label: Text('$d 天'),
                  ),
              ],
              selected: <int>{_days},
              showSelectedIcon: false,
              style: ButtonStyle(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onSelectionChanged: (selection) {
                if (selection.isEmpty) return;
                _selectDays(selection.first);
              },
            ),
            const SizedBox(height: 12),
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: _summaryCard(
                      context,
                      key: const Key('fixed_costs_summary_expected'),
                      label: '预计合计',
                      value: '¥${formatFixedCostYuan(expectedTotal)}',
                      color: cs.primary,
                      icon: Icons.hourglass_bottom,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _summaryCard(
                      context,
                      key: const Key('fixed_costs_summary_charged'),
                      label: '已扣合计',
                      value: '¥${formatFixedCostYuan(chargedTotal)}',
                      color: kSuccess,
                      icon: Icons.check_circle_outline,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _summaryCard(
                      context,
                      key: const Key('fixed_costs_summary_overdue'),
                      label: '逾期笔数',
                      value: '$overdueCount 笔',
                      color: overdueCount > 0 ? kDanger : cs.onSurfaceVariant,
                      icon: Icons.error_outline,
                    ),
                  ),
                ],
              ),
            ),
            if (_summarySkippedCount() > 0) ...[
              const SizedBox(height: 8),
              _skippedNote(context),
            ],
            if (_duplicateGroupMessages().isNotEmpty) ...[
              const SizedBox(height: 8),
              _duplicateHint(context),
            ],
            const SizedBox(height: 6),
            content,
          ],
        ),
      ),
    );
  }

  Widget _summaryCard(
    BuildContext context, {
    required Key key,
    required String label,
    required String value,
    required Color color,
    required IconData icon,
  }) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Card(
      key: key,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 14, color: color),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: tt.labelMedium?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                value,
                style: tt.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: color,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _dateHeader(
    BuildContext context,
    String date,
    List<_FixedCostItem> items,
  ) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    // 分组里只要有一条处于逾期状态，昨天到期的分组头也按「逾期 1 天」展示。
    final anyOverdue = items.any((i) => i.status == 'overdue');
    final days =
        date.isEmpty ? '' : _relativeDay(date, overdue: anyOverdue);
    final showRelative =
        days.isNotEmpty && items.any((i) => i.status != 'charged');
    final overdue = showRelative && days.startsWith('逾期');
    final title = date.isEmpty
        ? '未设置日期'
        : (showRelative ? '$date · $days' : date);
    return Padding(
      padding: const EdgeInsets.only(top: 14, bottom: 8),
      child: Row(
        children: [
          Icon(
            Icons.event_outlined,
            size: 16,
            color: overdue ? kDanger : cs.onSurfaceVariant,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: tt.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
                color: overdue ? kDanger : cs.onSurface,
              ),
            ),
          ),
          Text(
            '${items.length} 笔',
            style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _skippedNote(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final count = _summarySkippedCount();
    final total = _summarySkippedTotal();
    return Row(
      key: const Key('fixed_costs_skipped_note'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.skip_next_outlined, size: 15, color: cs.onSurfaceVariant),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            '已跳过 $count 笔（合计 ¥${formatFixedCostYuan(total)}），不计入预计/已扣/逾期；下期仍按原规则生成',
            style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
      ],
    );
  }

  Widget _duplicateHint(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final messages = _duplicateGroupMessages();
    return Container(
      key: const Key('fixed_costs_duplicate_hint'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: kWarning.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: kWarning.withValues(alpha: 0.30)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.link_outlined, size: 16, color: kWarning),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '疑似同一笔扣款（仅提示，不会自动合并）',
                  style: tt.labelMedium?.copyWith(
                    color: kWarning,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                for (final m in messages)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      m,
                      style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '如确认是同一笔扣款，可对其中一条选择「跳过一次」；预测不会自动生成真实交易',
                    style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _itemCard(BuildContext context, _FixedCostItem item) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final color = _statusColor(cs, item.status);
    final skipped = item.skipped || item.status == 'skipped';
    final overdue = item.status == 'overdue' && !skipped;
    final charged = item.status == 'charged';
    final relative = (skipped || charged)
        ? ''
        : _relativeDay(item.dueDate, overdue: overdue);
    final meta = relative.isEmpty
        ? (item.dueDate.isEmpty ? '日期待补' : item.dueDate)
        : '${item.dueDate.isEmpty ? '日期待补' : item.dueDate} · $relative';
    final busy = _busy.contains(item.id);
    final base = item.baseAmount;
    final adjusted = !skipped &&
        base != null &&
        (item.amount - base).abs() > 0.004;
    final canAdjust = !charged;
    final showRestore = skipped || item.adjustmentVersion > 0 || adjusted;

    Widget act(
      String suffix,
      String label,
      VoidCallback onTap, {
      bool primary = false,
    }) {
      final key = Key('fixed_cost_act_${suffix}_${item.id}');
      final child = Text(label, maxLines: 1, overflow: TextOverflow.ellipsis);
      final onPressed = busy ? null : onTap;
      return primary
          ? FilledButton.tonal(key: key, onPressed: onPressed, child: child)
          : TextButton(key: key, onPressed: onPressed, child: child);
    }

    return Card(
      key: Key('fixed_cost_item_${item.id}'),
      margin: const EdgeInsets.only(bottom: kGapItem),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              item.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: tt.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                                color: skipped
                                    ? cs.onSurfaceVariant
                                    : cs.onSurface,
                                decoration: skipped
                                    ? TextDecoration.lineThrough
                                    : null,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: cs.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              _kindLabel(item.kind),
                              style: tt.labelSmall?.copyWith(
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Icon(
                            Icons.schedule,
                            size: 13,
                            color: overdue ? kDanger : cs.onSurfaceVariant,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              meta,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: tt.labelSmall?.copyWith(
                                color: overdue
                                    ? kDanger
                                    : cs.onSurfaceVariant,
                                fontWeight: overdue ? FontWeight.w600 : null,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      '¥${formatFixedCostYuan(item.amount)}',
                      key: Key('fixed_cost_amount_${item.id}'),
                      style: tt.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: overdue
                            ? kDanger
                            : (skipped ? cs.onSurfaceVariant : cs.onSurface),
                        decoration: skipped
                            ? TextDecoration.lineThrough
                            : null,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: color.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: color.withValues(alpha: 0.3)),
                      ),
                      child: Text(
                        _statusLabel(skipped ? 'skipped' : item.status),
                        style: TextStyle(
                          color: color,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
            if (skipped)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '已跳过本次，下期仍按原规则生成；不计入预计/已扣/逾期',
                  key: Key('fixed_cost_skipped_${item.id}'),
                  style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            if (adjusted)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '本次金额已改为 ¥${formatFixedCostYuan(item.amount)}（规则默认 ¥${formatFixedCostYuan(base)}，仅本期生效）',
                  key: Key('fixed_cost_adjusted_${item.id}'),
                  style: tt.labelSmall?.copyWith(color: kWarning),
                ),
              ),
            if (item.possibleDuplicate && !skipped)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.link_outlined, size: 14, color: kWarning),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        '疑似与其他固定开销是同一笔扣款（同日到期、金额相同或标题相近），请核对；不会自动合并',
                        key: Key('fixed_cost_dup_${item.id}'),
                        style: tt.labelSmall?.copyWith(color: kWarning),
                      ),
                    ),
                  ],
                ),
              ),
            if (canAdjust) ...[
              const SizedBox(height: 2),
              Wrap(
                spacing: 2,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (busy)
                    Padding(
                      padding: const EdgeInsets.only(left: 8, right: 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '处理中…',
                            style: tt.labelSmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (!skipped)
                    act(
                      'skip',
                      '跳过一次',
                      () => _onSkip(context, item),
                      primary: true,
                    ),
                  act(
                    'amount',
                    '改当次金额',
                    () => _onChangeAmount(context, item),
                    primary: skipped,
                  ),
                  if (showRestore)
                    act(
                      'restore',
                      '恢复默认',
                      () => _onRestore(context, item),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 调整动作：跳过一次 / 改当次金额 / 恢复默认（POST /api/fixed-costs/adjustments）
  // ---------------------------------------------------------------------------

  void _snack(String msg) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<bool> _confirmDialog(
    BuildContext context, {
    required String title,
    required String message,
    required String confirmLabel,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          title: Text(title),
          content: SingleChildScrollView(child: Text(message)),
          actions: [
            TextButton(
              key: const Key('fixed_cost_dialog_cancel'),
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('fixed_cost_dialog_confirm'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(confirmLabel),
            ),
          ],
        );
      },
    );
    return ok == true;
  }

  Future<int?> _amountDialog(
    BuildContext context,
    _FixedCostItem item,
  ) {
    // 控制器由弹窗自己的 State 持有，随路由真正卸载时再释放；否则退场
    // 动画期间 TextField 仍会引用已 dispose 的 controller，触发框架断言。
    return showDialog<int>(
      context: context,
      builder: (ctx) => _FixedCostAmountDialog(item: item),
    );
  }

  Future<void> _onSkip(BuildContext context, _FixedCostItem item) async {
    if (_busy.contains(item.id)) return;
    final ok = await _confirmDialog(
      context,
      title: '跳过一次',
      message:
          '跳过后「${item.title}」本期（${item.dueDate.isEmpty ? '本期待扣' : item.dueDate}）不再计入预计/已扣/逾期，下期仍按原规则生成。不会生成或修改真实交易。',
      confirmLabel: '跳过一次',
    );
    if (!ok || !mounted) return;
    await _adjust(item, 'skip');
  }

  Future<void> _onChangeAmount(
    BuildContext context,
    _FixedCostItem item,
  ) async {
    if (_busy.contains(item.id)) return;
    final cents = await _amountDialog(context, item);
    if (cents == null || !mounted) return;
    await _adjust(item, 'set_amount', amount: cents / 100);
  }

  Future<void> _onRestore(BuildContext context, _FixedCostItem item) async {
    if (_busy.contains(item.id)) return;
    final base = item.baseAmount ?? item.amount;
    final ok = await _confirmDialog(
      context,
      title: '恢复默认',
      message:
          '撤销本期调整后，「${item.title}」将恢复按规则默认金额 ¥${formatFixedCostYuan(base)} 预计扣款，并重新计入统计。',
      confirmLabel: '恢复默认',
    );
    if (!ok || !mounted) return;
    await _adjust(item, 'restore');
  }

  String _adjustErrorText(ApiException e) {
    switch (e.code) {
      case 'version_conflict':
        return '该笔开销已被他人更新，已为你刷新，请重试';
      case 'idempotency_conflict':
        return '重复提交冲突，已刷新列表，请重试';
      case 'forbidden':
        return '没有权限调整该周期记账（仅规则归属人可调整）';
      case 'occurrence_not_found':
        return '该期扣款已不存在，已刷新列表';
      case 'invalid_amount':
        return '金额需大于 0、最多两位小数且不超过 9,999,999.99';
      case 'invalid_key':
      case 'invalid_body':
      case 'not_found':
        return '服务端暂不支持调整该条目（${e.code}）';
    }
    final msg = e.message.trim();
    if (msg.isNotEmpty && msg != (e.code ?? '')) return msg;
    return '调整失败（${e.statusCode}），请稍后重试';
  }

  Future<void> _adjust(_FixedCostItem item, String action, {double? amount}) async {
    if (_busy.contains(item.id)) return;
    setState(() => _busy.add(item.id));
    try {
      final idem =
          'fc-$action-${item.id}-${item.adjustmentVersion}-${DateTime.now().microsecondsSinceEpoch}-${_idemSeq++}';
      await _client.adjustFixedCost(
        key: item.id,
        action: action,
        amount: amount,
        expectedVersion: item.adjustmentVersion,
        idempotencyKey: idem,
      );
      if (!mounted) return;
      setState(() => _busy.remove(item.id));
      final String msg;
      if (action == 'skip') {
        msg = '已跳过本期「${item.title}」，下期照常';
      } else if (action == 'set_amount') {
        msg = '已将本期金额改为 ¥${formatFixedCostYuan(amount ?? 0)}（仅本次生效）';
      } else {
        msg = '已恢复默认金额：${item.title}';
      }
      _snack(msg);
      await _fetch(silent: true, tolerant: true);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busy.remove(item.id));
      _snack(_adjustErrorText(e));
      if (e.statusCode == 409 || e.statusCode == 404 || e.statusCode == 400) {
        await _fetch(silent: true, tolerant: true);
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _busy.remove(item.id));
      _snack('调整失败，请检查网络后重试');
    }
  }
}

/// 「改当次金额」弹窗：由自己的 State 持有并释放 TextEditingController，
/// 避免在路由退场动画期间 controller 已被外层 dispose 而触发框架断言。
class _FixedCostAmountDialog extends StatefulWidget {
  final _FixedCostItem item;

  const _FixedCostAmountDialog({required this.item});

  @override
  State<_FixedCostAmountDialog> createState() => _FixedCostAmountDialogState();
}

class _FixedCostAmountDialogState extends State<_FixedCostAmountDialog> {
  late final TextEditingController _controller;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(
      text: formatFixedCostYuan(widget.item.amount),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final cents = parseYuanToCents(_controller.text);
    if (cents == null) {
      setState(
        () => _errorText = '请输入大于 0 的金额，最多两位小数（上限 9,999,999.99）',
      );
      return;
    }
    Navigator.of(context).pop(cents);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final item = widget.item;
    return AlertDialog(
      title: const Text('改当次金额'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '「${item.title}」${item.dueDate.isEmpty ? '' : ' · ${item.dueDate}'}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: tt.bodyMedium,
            ),
            const SizedBox(height: 4),
            Text(
              '只覆盖本期待扣金额，不改规则默认金额，也不会生成真实交易。',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('fixed_cost_amount_input'),
              controller: _controller,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                prefixText: '¥ ',
                hintText: '0.00',
                errorText: _errorText,
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const Key('fixed_cost_dialog_cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('fixed_cost_dialog_confirm'),
          onPressed: _submit,
          child: const Text('保存本次金额'),
        ),
      ],
    );
  }
}
