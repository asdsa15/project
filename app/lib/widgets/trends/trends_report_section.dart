import 'package:material_ui/material_ui.dart';

import '../../services/app_state.dart';
import '../../services/report_service.dart';
import 'trend_charts.dart';
import 'trend_view_math.dart';

// DS 2.0 语义色：支出 / 净消费 = 暖陶土；收入 = 鼠尾草（与 trend_charts.dart 内图表一致）。
const Color _kExpenseColor = kTrendExpenseColor;
const Color _kIncomeColor = kTrendIncomeColor;

String trendGranularityLabel(String granularity) {
  switch (granularity) {
    case 'week':
      return '按周';
    case 'month':
      return '按月';
    default:
      return '按日';
  }
}

/// 趋势页 v1.6 三图区块：
/// 1) 支出趋势（按日近 14 天 / 按周近 8 周 / 按月近 6 个月，支出与收入折线）；
/// 2) 分类占比（环形图 + 图例）；
/// 3) 结余与预算进度（各周期结余柱状图 + 分类预算进度条）。
///
/// 数据来自 `GET /api/reports/trends`（只含当前成员）；覆盖加载 / 错误重试 /
/// 未连接 / 空数据三种非正常态，绝不显示假数据。
///
/// v2.0：图表内部改用 fl_chart（见 trend_charts.dart），并新增「现金流视角 / 净消费视角」
/// 切换；默认现金流视角，文案与数值与 v1.7 完全一致（旧测试零改动通过）。
class TrendsReportSection extends StatefulWidget {
  final AppState state;
  final ReportService? reportService;
  const TrendsReportSection({super.key, required this.state, this.reportService});

  @override
  State<TrendsReportSection> createState() => _TrendsReportSectionState();
}

class _TrendsReportSectionState extends State<TrendsReportSection> {
  String _granularity = 'day';
  TrendViewMode _viewMode = TrendViewMode.cashflow;
  bool _loading = true;
  String? _error;
  ReportTrendsModel? _data;
  int _seq = 0;
  String _configKey = '';

  bool get _configured => widget.reportService != null || widget.state.isConfigured;

  String get _currentConfigKey =>
      '${widget.state.serverUrl}\n${widget.state.apiKey}\n${widget.state.currentMember?['id']}';

  @override
  void initState() {
    super.initState();
    _configKey = _currentConfigKey;
    widget.state.addListener(_onStateChanged);
    _load(initial: true);
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant TrendsReportSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_onStateChanged);
      widget.state.addListener(_onStateChanged);
      _configKey = _currentConfigKey;
      _load();
    } else if (oldWidget.reportService != widget.reportService) {
      _load();
    }
  }

  void _onStateChanged() {
    // 只有连接配置或当前成员变化时才重新拉取（普通同步刷新不重复请求）。
    if (_currentConfigKey != _configKey) {
      _configKey = _currentConfigKey;
      _load();
    }
  }

  String _describeError(Object e) {
    if (e is ReportApiException) return e.message;
    return e.toString();
  }

  Future<void> _load({bool initial = false}) async {
    final seq = ++_seq;
    if (!_configured) {
      if (initial) {
        _loading = false;
        _data = null;
        _error = null;
      } else {
        setState(() {
          _loading = false;
          _data = null;
          _error = null;
        });
      }
      return;
    }
    if (initial) {
      _loading = true;
      _error = null;
    } else {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    final service = widget.reportService ??
        ReportService(baseUrl: widget.state.serverUrl, apiKey: widget.state.apiKey);
    try {
      final data = await service.getTrends(granularity: _granularity);
      if (!mounted || seq != _seq) return;
      setState(() {
        _data = data;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      setState(() {
        _error = _describeError(e);
        _loading = false;
      });
    }
  }

  void _switchGranularity(String next) {
    if (next == _granularity) return;
    setState(() => _granularity = next);
    _load();
  }

  void _switchViewMode(TrendViewMode next) {
    if (next == _viewMode) return;
    setState(() => _viewMode = next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return TrendViewScope(
      mode: _viewMode,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text('收支与预算趋势', style: theme.textTheme.titleMedium)),
              Flexible(
                child: Text(
                  _configured ? '仅统计当前成员' : '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: TextStyle(fontSize: 11.5, color: theme.colorScheme.onSurfaceVariant),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: SegmentedButton<String>(
                key: const Key('trend-granularity-switch'),
                showSelectedIcon: false,
                style: const ButtonStyle(visualDensity: VisualDensity.compact),
                segments: const [
                  ButtonSegment(value: 'day', label: Text('按日')),
                  ButtonSegment(value: 'week', label: Text('按周')),
                  ButtonSegment(value: 'month', label: Text('按月')),
                ],
                selected: {_granularity},
                onSelectionChanged: (v) => _switchGranularity(v.first),
              ),
            ),
          ),
          const SizedBox(height: 8),
          // v2.0 双视角切换：现金流视角（默认，实际发生额）/ 净消费视角（支出、分类、预算扣减退款）。
          Align(
            alignment: Alignment.centerLeft,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: SegmentedButton<TrendViewMode>(
                key: const Key('trends_view_mode_switch'),
                showSelectedIcon: false,
                style: const ButtonStyle(visualDensity: VisualDensity.compact),
                segments: const [
                  ButtonSegment<TrendViewMode>(
                    value: TrendViewMode.cashflow,
                    label: Text('现金流视角', key: Key('trends_view_toggle_cashflow')),
                  ),
                  ButtonSegment<TrendViewMode>(
                    value: TrendViewMode.net,
                    label: Text('净消费视角', key: Key('trends_view_toggle_net')),
                  ),
                ],
                selected: {_viewMode},
                onSelectionChanged: (v) => _switchViewMode(v.first),
              ),
            ),
          ),
          const SizedBox(height: 10),
          if (!_configured)
            _notConnectedCard(context)
          else if (_loading)
            _loadingCard(context)
          else if (_error != null)
            _errorCard(context)
          else if (_data != null)
            ..._dataCards(context, _data!)
          else
            _notConnectedCard(context),
        ],
      ),
    );
  }

  Widget _notConnectedCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const Key('trends-not-connected'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('尚未连接服务器，暂时无法加载支出趋势、分类占比与预算进度', style: TextStyle(fontSize: 13, height: 1.5, color: cs.onSurfaceVariant)),
            const SizedBox(height: 4),
            Text('连接后在「我的」页配置服务器与 API Key 即可查看。', style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }

  Widget _loadingCard(BuildContext context) {
    return Card(
      key: const Key('trends-loading'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          children: [
            const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 12),
            Text('正在加载趋势数据…', style: TextStyle(fontSize: 13, color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }

  Widget _errorCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const Key('trends-error'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.error_outline, size: 18, color: cs.error),
                const SizedBox(width: 6),
                Expanded(child: Text('趋势数据加载失败：$_error', style: TextStyle(fontSize: 13, color: cs.error, height: 1.45))),
              ],
            ),
            const SizedBox(height: 8),
            FilledButton.tonal(
              key: const Key('trends-retry'),
              onPressed: _load,
              child: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _dataCards(BuildContext context, ReportTrendsModel data) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final small = TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant);
    // v2.0 双视角：报告接口只返回现金流口径；退款从当前账本（仅当前成员、已确认、未软删）提取，
    // 归属分类规则与服务端一致（见 trend_view_math.dart）。净消费视角下：
    // 支出 / 分类 / 预算已花都扣减退款，收入同时剔除退款入账，结余两视角一致。
    final owner = (widget.state.currentMember?['id'] ?? '').toString().trim();
    final refunds = extractTrendRefunds(widget.state.transactions, ownerId: owner.isEmpty ? null : owner);
    final refundIndex = TrendRefundIndex.build(refunds, data.points, granularity: data.granularity);
    final net = _viewMode == TrendViewMode.net;
    final totals = trendTotalsForMode(
      mode: _viewMode,
      totalsExpense: data.totalsExpense,
      totalsIncome: data.totalsIncome,
      totalsNet: data.totalsNet,
      refundInRange: refundIndex.total,
    );
    final categories = net
        ? trendNetCategories(data.categories, refundIndex.inRange, netTotal: totals.expense)
        : data.categories;
    final budget = trendBudgetForMode(data.budget, refunds, _viewMode);
    final monthRefund = net ? refundIndex.refundsInMonth(data.budget.month) : 0.0;
    return [
      Card(
        key: const Key('trend-card-expense'),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(child: Text(net ? '净消费趋势' : '支出趋势', style: theme.textTheme.titleMedium)),
                  Flexible(
                    child: Text(
                      '${data.rangeLabel} · ${trendGranularityLabel(data.granularity)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: small,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 14,
                runSpacing: 4,
                children: [
                  Text('${net ? '净消费' : '支出'} ${formatMoney(totals.expense)}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _kExpenseColor)),
                  if (net && totals.refund > 0)
                    Text('退款抵减 -${formatMoney(totals.refund)}', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
                  Text('收入 ${formatMoney(totals.income)}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _kIncomeColor)),
                  Text('结余 ${formatMoney(totals.net)}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                ],
              ),
              const SizedBox(height: 10),
              if (!data.hasData)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  child: Center(
                    child: Text('所选区间暂无收支记录，先记一笔账再看趋势', style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                  ),
                )
              else ...[
                ExpenseTrendChart(
                  key: const Key('trend-expense-chart'),
                  points: data.points,
                  refunds: refunds,
                  granularity: data.granularity,
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    _legendDot(_kExpenseColor, net ? '净消费' : '支出'),
                    const SizedBox(width: 14),
                    _legendDot(_kIncomeColor, '收入'),
                    const SizedBox(width: 8),
                    Expanded(
                      child: data.rangeStart.isNotEmpty && data.rangeEnd.isNotEmpty
                          ? Text(
                              '${data.rangeStart} ~ ${data.rangeEnd}',
                              textAlign: TextAlign.right,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: small,
                            )
                          : const SizedBox.shrink(),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      const SizedBox(height: 12),
      Card(
        key: const Key('trend-card-category'),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(child: Text('分类占比', style: theme.textTheme.titleMedium)),
                  Flexible(
                    child: Text(
                      '${net ? '按净消费金额' : '按支出金额'} · ${data.rangeLabel}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: small,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (categories.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 18),
                  child: Center(
                    child: Text('所选区间暂无支出分类数据', style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                  ),
                )
              else
                CategoryDonutChart(
                  key: const Key('trend-category-chart'),
                  categories: categories,
                  total: totals.expense,
                  centerLabel: net ? '净消费' : '总支出',
                ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 12),
      Card(
        key: const Key('trend-card-budget'),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(child: Text('结余与预算进度', style: theme.textTheme.titleMedium)),
                  Flexible(
                    child: Text(
                      data.budget.month.isNotEmpty ? '${data.budget.month} 预算' : '预算进度',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: small,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (data.hasData) ...[
                Text('各周期结余（收入 − 支出）', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                const SizedBox(height: 4),
                NetBarChart(
                  key: const Key('trend-net-chart'),
                  points: data.points,
                  refunds: refunds,
                  granularity: data.granularity,
                ),
              ] else
                Text('所选区间暂无收支记录', style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
              const SizedBox(height: 6),
              const Divider(height: 20),
              ..._budgetBlock(context, budget, refundOffset: monthRefund),
            ],
          ),
        ),
      ),
    ];
  }

  List<Widget> _budgetBlock(BuildContext context, TrendBudget budget, {double refundOffset = 0}) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    if (!budget.hasAny || budget.totalBudget == null) {
      return [
        Text(
          '${budget.month} 尚未设置预算，可在上方「设置预算」中添加总预算或分类预算。',
          style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant),
        ),
      ];
    }
    final usedPct = budget.usedPct ?? 0;
    final progress = (usedPct / 100).clamp(0.0, 1.0);
    final remaining = budget.remaining ?? 0;
    return [
      Row(
        children: [
          Expanded(child: Text('${budget.month} 预算进度', style: theme.textTheme.titleSmall)),
          Text(
            budget.overBudget ? '已超支' : '按预算执行中',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: budget.overBudget ? cs.error : cs.primary),
          ),
        ],
      ),
      const SizedBox(height: 6),
      Wrap(
        spacing: 14,
        runSpacing: 4,
        children: [
          Text('总预算 ${formatMoney(budget.totalBudget)}', style: const TextStyle(fontSize: 12.5)),
          Text('已花 ${formatMoney(budget.totalSpent)}', style: const TextStyle(fontSize: 12.5)),
          Text(
            budget.overBudget ? '已超支 ${formatMoney(remaining.abs())}' : '还可花 ${formatMoney(remaining)}',
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: budget.overBudget ? cs.error : cs.primary),
          ),
        ],
      ),
      const SizedBox(height: 8),
      ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          value: progress,
          minHeight: 8,
          backgroundColor: cs.surfaceContainerHighest,
          color: budget.overBudget ? cs.error : cs.primary,
        ),
      ),
      const SizedBox(height: 4),
      Text(
        '已使用总预算的 ${usedPct.toStringAsFixed(1)}%${budget.derivedTotal ? '（按分类预算合计）' : ''}',
        style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
      ),
      if (refundOffset > 0)
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(
            '已抵减当月退款 ${formatMoney(refundOffset)}',
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
          ),
        ),
      if (budget.items.isNotEmpty) ...[
        const SizedBox(height: 12),
        BudgetBarsChart(key: const Key('trend-budget-chart'), items: budget.items),
      ],
    ];
  }

  Widget _legendDot(Color c, String t) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 10, height: 10, decoration: BoxDecoration(color: c, shape: BoxShape.circle)),
          const SizedBox(width: 4),
          Text(t, style: const TextStyle(fontSize: 12)),
        ],
      );
}
