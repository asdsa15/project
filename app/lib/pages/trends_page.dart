import 'package:flutter/material.dart';
import 'cash_calendar_page.dart';
import '../services/app_state.dart';
import '../services/report_service.dart';
import '../utils/budget_view.dart';
import '../widgets/trends/trends_report_section.dart';
import 'report_detail_page.dart';
import 'life_planner/budget_period_page.dart';

/// 趋势页的三个视图：收支（默认）、作息、专注。
/// 从账本进趋势默认落在「收支」，未开启的健康/作息数据不会抢占首屏。
enum TrendsView { finance, sleep, focus }

extension TrendsViewMeta on TrendsView {
  String get label => switch (this) {
        TrendsView.finance => '收支',
        TrendsView.sleep => '作息',
        TrendsView.focus => '专注',
      };

  /// 顶部切换控件的稳定 key，便于测试与自动化点击。
  String get tabKey => switch (this) {
        TrendsView.finance => 'trends-tab-finance',
        TrendsView.sleep => 'trends-tab-sleep',
        TrendsView.focus => 'trends-tab-focus',
      };

  IconData get icon => switch (this) {
        TrendsView.finance => Icons.receipt_long_outlined,
        TrendsView.sleep => Icons.bedtime_outlined,
        TrendsView.focus => Icons.timer_outlined,
      };
}

/// 把作息/屏幕指标解析成分钟数；缺失、null、空串、非数值、非有限、负数都返回 null（缺失值）。
/// 真实录入的 0 返回 0.0（有效零值），由展示层用「0.0h」而不是占位符呈现。
double? trendsMetricMinutes(dynamic raw) {
  double? value;
  if (raw is num) {
    value = raw.toDouble();
  } else if (raw is String) {
    value = double.tryParse(raw.trim());
  }
  if (value == null || !value.isFinite || value < 0) return null;
  return value;
}

/// 一条作息/屏幕指标是否含有可展示的有效数据。
/// 字段缺失、null、非数值、≤0 都视为「无数据」，避免把缺失值画成有效的 0 小时。
bool trendsMetricHasData(Map<String, dynamic> m) {
  final s = trendsMetricMinutes(m['sleep_duration_min']);
  final c = trendsMetricMinutes(m['screen_time_min']);
  return (s != null && s > 0) || (c != null && c > 0);
}

/// 作息/屏幕时长展示：缺失值显示「—」，真实 0 显示「0.0h」，其余保留一位小数。
String formatTrendsHours(double? minutes) {
  if (minutes == null) return '—';
  return '${(minutes / 60.0).toStringAsFixed(1)}h';
}

/// 金额格式：整数值去小数，否则保留两位；绝对值 ≥ 10000 时加千分位逗号。
/// 较小的金额（如 ¥3000）保持原样不加逗号，与既有页面和测试一致。
String formatTrendsYuan(double v) {
  // NaN/∞ 无法转成整数分；按「无金额」显示 0，避免页面格式化时抛异常。
  if (!v.isFinite) return '0';
  final abs = v.abs();
  final cents = (abs * 100).round();
  final whole = cents ~/ 100;
  final frac = cents % 100;
  var w = whole.toString();
  if (whole >= 10000) {
    w = w.replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');
  }
  return frac == 0 ? w : '$w.${frac.toString().padLeft(2, '0')}';
}

/// 专注记录的时长（秒）：只接受有限数值 / 数值字符串，≤0 或无效视为缺失。
int? trendsFocusDurationSeconds(dynamic raw) {
  num? value;
  if (raw is num) {
    value = raw;
  } else if (raw is String) {
    value = num.tryParse(raw.trim());
  }
  if (value == null || !value.isFinite) return null;
  final seconds = value.toInt();
  return seconds > 0 ? seconds : null;
}

/// 解析专注记录的开始时间（服务端存 UTC ISO 字符串），统一转成本地时间。
DateTime? trendsParseLocalTime(dynamic raw) {
  if (raw == null) return null;
  final text = raw.toString().trim();
  if (text.isEmpty) return null;
  return DateTime.tryParse(text)?.toLocal();
}

String _dateKey(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 一次有效的专注记录（用于「最近专注记录」）。
class FocusSessionEntry {
  final DateTime startedAt;
  final int seconds;
  final String task;
  const FocusSessionEntry({required this.startedAt, required this.seconds, required this.task});
}

/// 某一天（本地日期）的专注汇总。
class FocusDaySummary {
  final DateTime day;
  final int seconds;
  final int sessions;
  const FocusDaySummary({required this.day, required this.seconds, required this.sessions});
}

/// 过滤出有效专注记录：未删除、有可解析的开始时间、时长 > 0。
/// 已删除 / 缺字段 / 时长为 0 或负数的脏数据直接忽略，不参与任何统计。
List<Map<String, dynamic>> trendsValidFocusSessions(List<Map<String, dynamic>> sessions) {
  final result = <Map<String, dynamic>>[];
  for (final row in sessions) {
    if (row['deleted_at'] != null) continue;
    if (trendsParseLocalTime(row['started_at']) == null) continue;
    if (trendsFocusDurationSeconds(row['duration_sec']) == null) continue;
    result.add(row);
  }
  return result;
}

/// 近 7 天（含今天，按本地日期）的专注汇总，按日期升序固定返回 7 条；没有记录的日期为 0。
List<FocusDaySummary> buildTrendsFocusDays(List<Map<String, dynamic>> sessions, {DateTime? now}) {
  final base = (now ?? DateTime.now()).toLocal();
  final today = DateTime(base.year, base.month, base.day);
  final start = DateTime(today.year, today.month, today.day - 6);
  final secondsByDay = <String, int>{};
  final countByDay = <String, int>{};
  for (final row in trendsValidFocusSessions(sessions)) {
    final started = trendsParseLocalTime(row['started_at'])!;
    final day = DateTime(started.year, started.month, started.day);
    if (day.isBefore(start) || day.isAfter(today)) continue;
    final seconds = trendsFocusDurationSeconds(row['duration_sec'])!;
    final key = _dateKey(day);
    secondsByDay[key] = (secondsByDay[key] ?? 0) + seconds;
    countByDay[key] = (countByDay[key] ?? 0) + 1;
  }
  return List<FocusDaySummary>.generate(7, (i) {
    final day = DateTime(start.year, start.month, start.day + i);
    final key = _dateKey(day);
    return FocusDaySummary(day: day, seconds: secondsByDay[key] ?? 0, sessions: countByDay[key] ?? 0);
  });
}

/// 最近的有效专注记录（按开始时间倒序，最多 [limit] 条）。
/// 开始日期晚于「今天」的记录（明显是时钟偏差或脏数据）与 7 日汇总保持一致，不在这里展示。
List<FocusSessionEntry> buildTrendsRecentFocus(
  List<Map<String, dynamic>> sessions, {
  int limit = 5,
  DateTime? now,
}) {
  final base = (now ?? DateTime.now()).toLocal();
  final today = DateTime(base.year, base.month, base.day);
  final entries = <FocusSessionEntry>[];
  for (final row in trendsValidFocusSessions(sessions)) {
    final started = trendsParseLocalTime(row['started_at'])!;
    final day = DateTime(started.year, started.month, started.day);
    if (day.isAfter(today)) continue;
    final seconds = trendsFocusDurationSeconds(row['duration_sec'])!;
    final task = (row['task'] ?? '').toString().trim();
    entries.add(FocusSessionEntry(startedAt: started, seconds: seconds, task: task));
  }
  entries.sort((a, b) => b.startedAt.compareTo(a.startedAt));
  return entries.take(limit).toList();
}

/// 专注时长可读文案：0 秒是有效零值「0 分钟」；满 1 小时显示「x 小时 y 分」。
String formatTrendsDuration(int seconds) {
  if (seconds <= 0) return '0 分钟';
  final totalMinutes = seconds ~/ 60;
  if (totalMinutes <= 0) return '$seconds 秒';
  final hours = totalMinutes ~/ 60;
  final minutes = totalMinutes % 60;
  if (hours <= 0) return '$minutes 分钟';
  if (minutes == 0) return '$hours 小时';
  return '$hours 小时 $minutes 分';
}

/// 专注柱状图顶部的小号时长标签（避免 7 列柱图在窄屏上文字溢出）。
String formatFocusCompact(int seconds) {
  if (seconds <= 0) return '0';
  if (seconds < 60) return '${seconds}s';
  final minutes = seconds ~/ 60;
  if (minutes < 60) return '${minutes}m';
  final hours = minutes / 60.0;
  if (hours >= 10) return '${hours.round()}h';
  final fixed = hours.toStringAsFixed(1);
  return '${fixed.endsWith('.0') ? fixed.substring(0, fixed.length - 2) : fixed}h';
}

/// 趋势与预算：三视图（收支 / 作息 / 专注）。
/// - 收支（默认首屏）：本月预算总览 + v1.6 三图（支出趋势/分类占比/结余与预算进度，按日/周/月，可自绘）；
///   预算与收支图同屏，三图区域内部自带加载/错误/空态，加载时预算卡保留不白屏。
/// - 作息：睡眠 × 屏幕时长 7 日联动趋势 + 近 12 周作息打卡热力图；无作息记录时折叠热力图，
///   只显示轻量空态（健康/作息模块未开启时给出提示，不抢占默认首屏）。
/// - 专注：专注记录的近 7 天汇总柱状图与最近记录；无记录时显示「暂无专注记录」空态。
class TrendsPage extends StatelessWidget {
  final AppState state;

  /// 可选注入（测试或外部复用）；为空时按 [state] 的 serverUrl/apiKey 自建。
  final ReportService? reportService;

  /// 进入趋势页时选中的视图；默认「收支」（从账本进趋势默认收支）。
  final TrendsView initialView;

  const TrendsPage({
    super.key,
    required this.state,
    this.reportService,
    this.initialView = TrendsView.finance,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('趋势与预算'),
        actions: [
IconButton(tooltip:'资金日历',icon:const Icon(Icons.calendar_month_outlined,size:21),onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:(_)=>CashCalendarPage(state:state)))),
          IconButton(
            key: const Key('reports-center-entry'),
            tooltip: '报告中心',
            icon: const Icon(Icons.description_outlined),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => ReportCenterPage(state: state, reportService: reportService),
              ),
            ),
          ),
        ],
      ),
      body: _TrendsBody(page: this),
    );
  }

  // ---------- 三个视图 ----------

  Widget _buildFinanceView(BuildContext context) {
    final overview = buildBudgetOverview(
      budgets: state.budgets,
      month: state.currentMonthKey,
      spentByCategory: state.currentMonthExpenseByCategory,
    );
    return ListView(
      key: const PageStorageKey<String>('trends-finance-scroll'),
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
      children: [
        // 预算固定在最上方，与收支三图同屏；三图 loading/error 时预算卡保留，不白屏。
        _buildBudgetCard(context, overview),
        const SizedBox(height: 12),
        TrendsReportSection(state: state, reportService: reportService),
      ],
    );
  }

  Widget _buildSleepView(BuildContext context) {
    final trackingOff = !state.enableMetricsTracking;
    // 只取近 7 天里有有效数据的记录；缺失值/全 0 不画成「有效零值」。
    final rawList = state.metrics.take(7).toList();
    final list = rawList.where(trendsMetricHasData).toList().reversed.toList();
    return ListView(
      key: const PageStorageKey<String>('trends-sleep-scroll'),
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
      children: [
        if (list.isEmpty)
          // 无作息记录：只保留轻量空态，整块热力图折叠（不构建），避免空白网格占据首屏。
          _buildEmptyMetricsCard(context, hadRecords: rawList.isNotEmpty, trackingOff: trackingOff)
        else ...[
          if (trackingOff) ...[
            _buildSleepDisabledHint(context),
            const SizedBox(height: 12),
          ],
          _buildMetricsCard(context, list),
          const SizedBox(height: 12),
          _buildHeatmapCard(context, state.metrics),
        ],
      ],
    );
  }

  Widget _buildFocusView(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final valid = trendsValidFocusSessions(state.focusSessions);
    final now = DateTime.now();
    final days = buildTrendsFocusDays(valid, now: now);
    final recent = buildTrendsRecentFocus(valid, limit: 5, now: now);
    final hasAny = days.any((d) => d.seconds > 0) || recent.isNotEmpty;
    if (!hasAny) {
      return ListView(
        key: const PageStorageKey<String>('trends-focus-scroll'),
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
        children: [
          Card(
            key: const Key('trends-focus-empty'),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('近 7 天专注趋势', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 10),
                  Text(
                    '暂无专注记录',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: cs.onSurface),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '在专注计时页完成一次专注后，这里会显示每日专注时长与最近记录。',
                    style: TextStyle(fontSize: 13, height: 1.5, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }
    final today = days.last;
    final weekTotal = days.fold<int>(0, (sum, d) => sum + d.seconds);
    final activeDays = days.where((d) => d.seconds > 0).length;
    return ListView(
      key: const PageStorageKey<String>('trends-focus-scroll'),
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
      children: [
        Card(
          key: const Key('trends-focus-card'),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('近 7 天专注趋势', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 10),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: _focusFigure(
                        context,
                        '今日专注',
                        formatTrendsDuration(today.seconds),
                        valueKey: const Key('trends-focus-today'),
                      ),
                    ),
                    Expanded(
                      child: _focusFigure(
                        context,
                        '近 7 天合计',
                        formatTrendsDuration(weekTotal),
                        valueKey: const Key('trends-focus-week-total'),
                      ),
                    ),
                    Expanded(
                      child: _focusFigure(
                        context,
                        '专注天数',
                        '$activeDays 天',
                        valueKey: const Key('trends-focus-days'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                _buildFocusChart(context, days),
                const SizedBox(height: 8),
                Text(
                  '柱高表示当天专注总时长；没有记录的日期显示为 0。',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Card(
          key: const Key('trends-focus-recent'),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('最近专注记录', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                for (final s in recent) _buildFocusSessionRow(context, s),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ---------- 预算 ----------

  static String _yuan(double v) {
    return formatTrendsYuan(v);
  }

  static String _plainAmount(double? v) {
    if (v == null || v <= 0) return '';
    if ((v - v.roundToDouble()).abs() < 0.005) return v.round().toString();
    return v.toStringAsFixed(2);
  }

  Widget _budgetFigure(BuildContext context, String label, String value, Color color, {Key? valueKey}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 11.5, color: Theme.of(context).colorScheme.onSurfaceVariant)),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(value, key: valueKey, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: color)),
        ),
      ],
    );
  }

  Widget _buildBudgetCard(BuildContext context, BudgetOverview overview) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final usedPct = overview.totalBudget > 0 ? overview.totalSpent / overview.totalBudget * 100 : 0.0;
    final hasBudget = overview.hasAnyBudget;
    // v2.0：pending 本就不计入预算/趋势，只做显性标注避免「账上怎么还是 0」的误解
    final pendingCount = state.pendingReviewTotal;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('本月预算（${overview.month}）', style: theme.textTheme.titleMedium),
                ),
                TextButton.icon(
                  onPressed: () => _editBudget(context, null),
                  icon: const Icon(Icons.tune, size: 16),
                  label: const Text('设置预算'),
                ),
              ],
            ),
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: InkWell(
                  key: const Key('trends-budget-period-entry'),
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => BudgetPeriodPage(state: state)),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('周 / 学期预算与建议', style: TextStyle(fontSize: 12, color: cs.primary, fontWeight: FontWeight.w600)),
                        Icon(Icons.chevron_right_rounded, size: 16, color: cs.primary),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 4),
            // 三个数字始终同屏：缺失值用「—」+ 弱化颜色占位，真实 0 元显示「¥0」，
            // 两者靠文案与颜色双重区分，不把缺失当成 0。
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: KeyedSubtree(
                    key: const Key('trends-budget-total'),
                    child: _budgetFigure(
                      context,
                      '总预算',
                      hasBudget ? '¥${_yuan(overview.totalBudget)}' : '—',
                      hasBudget ? cs.onSurface : cs.onSurfaceVariant,
                      valueKey: Key(hasBudget ? 'trends-budget-total-value' : 'trends-budget-missing-total'),
                    ),
                  ),
                ),
                Expanded(
                  child: KeyedSubtree(
                    key: const Key('trends-budget-spent'),
                    child: _budgetFigure(
                      context,
                      '本月已花',
                      '¥${_yuan(overview.totalSpent)}',
                      overview.overBudget ? cs.error : cs.onSurface,
                      valueKey: const Key('trends-budget-spent-value'),
                    ),
                  ),
                ),
                Expanded(
                  child: hasBudget
                      ? KeyedSubtree(
                          key: Key(overview.overBudget ? 'trends-budget-over' : 'trends-budget-remaining'),
                          child: _budgetFigure(
                            context,
                            overview.overBudget ? '已超支' : '还可花',
                            '¥${_yuan(overview.overBudget ? -overview.remaining : overview.remaining)}',
                            overview.overBudget ? cs.error : cs.primary,
                            valueKey: Key(overview.overBudget ? 'trends-budget-over-value' : 'trends-budget-remaining-value'),
                          ),
                        )
                      : KeyedSubtree(
                          key: const Key('trends-budget-remaining-missing'),
                          child: _budgetFigure(
                            context,
                            '还可花',
                            '—',
                            cs.onSurfaceVariant,
                            valueKey: const Key('trends-budget-missing-remaining'),
                          ),
                        ),
                ),
              ],
            ),
            if (pendingCount > 0)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '不含 $pendingCount 笔待核对',
                  key: const Key('trends-pending-note'),
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ),
            if (!hasBudget) ...[
              const SizedBox(height: 6),
              Text(
                '「—」表示尚未设置预算（缺失值）；「¥0」表示本月实际发生额为 0。',
                key: const Key('trends-budget-legend'),
                style: TextStyle(fontSize: 11.5, height: 1.4, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              Text(
                '还没有设置 ${overview.month} 的预算。点右上角「设置预算」添加总预算或分类预算，就能在这里看到本月已花、剩余和超支提醒。',
                style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant),
              ),
              if (overview.totalSpent > 0) ...[
                const SizedBox(height: 6),
                Text(
                  '本月已花 ¥${_yuan(overview.totalSpent)}，设置预算后可查看剩余与超支提醒。',
                  key: const Key('trends-budget-empty-spent'),
                  style: TextStyle(fontSize: 12.5, height: 1.5, color: cs.onSurfaceVariant),
                ),
              ],
            ] else ...[
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: overview.totalProgress,
                  minHeight: 8,
                  backgroundColor: cs.surfaceContainerHighest,
                  color: overview.overBudget ? cs.error : cs.primary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                overview.hasTotalBudget
                    ? (overview.overBudget
                        ? '已使用总预算的 ${usedPct.toStringAsFixed(0)}%，注意控制支出'
                        : '已使用总预算的 ${usedPct.toStringAsFixed(0)}%')
                    : '未单独设置总预算，以上按各分类预算合计；可在「设置预算」里添加「总预算」。',
                style: TextStyle(fontSize: 12, color: overview.overBudget ? cs.error : cs.onSurfaceVariant),
              ),
              if (overview.categories.isNotEmpty) ...[
                const Divider(height: 22),
                Text('分类预算', style: theme.textTheme.titleSmall),
                const SizedBox(height: 2),
                for (final line in overview.categories) _buildBudgetLine(context, line),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildBudgetLine(BuildContext context, BudgetLine line) {
    final cs = Theme.of(context).colorScheme;
    final over = line.overBudget;
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Row(
        children: [
          Expanded(child: Text(line.category)),
          const SizedBox(width: 8),
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                '¥${_yuan(line.spent)} / ¥${_yuan(line.budget)}',
                style: TextStyle(fontSize: 12, color: over ? cs.error : cs.onSurfaceVariant),
              ),
            ),
          ),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: line.progress,
              minHeight: 6,
              backgroundColor: cs.surfaceContainerHighest,
              color: over ? cs.error : cs.primary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            over ? '已超支 ¥${_yuan(-line.remaining)}' : '剩余 ¥${_yuan(line.remaining)}',
            style: TextStyle(fontSize: 11.5, color: over ? cs.error : cs.onSurfaceVariant),
          ),
        ],
      ),
      trailing: IconButton(
        tooltip: '调整${line.category}预算',
        icon: const Icon(Icons.edit_outlined, size: 18),
        onPressed: () => _editBudget(context, line),
      ),
    );
  }

  /// 设置/调整当前月预算：选分类（总预算或分类）→ 填金额 → 走 AppState.upsertBudget 落库并同步。
  Future<void> _editBudget(BuildContext context, BudgetLine? line) async {
    final month = state.currentMonthKey;
    final categories = <String>[
      ...kBudgetCategoryOrder,
      for (final b in state.budgets)
        if ((b['month'] ?? '').toString() == month)
          if (!kBudgetCategoryOrder.contains((b['category'] ?? '总预算').toString()))
            (b['category'] ?? '总预算').toString(),
    ];
    double? existingFor(String cat) {
      for (final b in state.budgets) {
        if ((b['month'] ?? '').toString() == month && (b['category'] ?? '总预算').toString() == cat) {
          final raw = b['amount'];
          return raw is num ? raw.toDouble() : double.tryParse(raw?.toString() ?? '');
        }
      }
      return null;
    }

    var selected = line?.category ?? '总预算';
    var amountText = _plainAmount(existingFor(selected));
    String? error;
    final saved = await showDialog<bool>(
      context: context,
      builder: (dCtx) => StatefulBuilder(
        builder: (dCtx, setS) {
          return AlertDialog(
            title: const Text('设置月度预算'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '预算月份：$month（跟随当前月份）',
                    style: TextStyle(fontSize: 12.5, color: Theme.of(dCtx).colorScheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final c in categories)
                        ChoiceChip(
                          label: Text(c),
                          selected: selected == c,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => setS(() {
                            selected = c;
                            error = null;
                            amountText = _plainAmount(existingFor(c));
                          }),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  // 切换分类时用 key 重建输入框并带出该分类已有金额；不用 controller，避免弹窗退场时被提前释放。
                  TextFormField(
                    key: ValueKey('budget-amount-$selected'),
                    initialValue: amountText,
                    autofocus: true,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    onChanged: (v) => amountText = v,
                    decoration: InputDecoration(
                      labelText: selected == '总预算' ? '每月总预算（元）' : '$selected 每月预算（元）',
                      prefixText: '¥ ',
                      helperText: '保存后立即更新本月预算；已有预算会带出当前金额，保存即覆盖。',
                      helperMaxLines: 2,
                      errorText: error,
                      errorMaxLines: 3,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dCtx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () async {
                  final amount = double.tryParse(amountText.trim());
                  if (amount == null || !amount.isFinite || amount <= 0) {
                    setS(() => error = '请输入大于 0 的金额，例如 3000 或 45.5');
                    return;
                  }
                  try {
                    await state.upsertBudget(month: month, category: selected, amount: amount);
                    if (dCtx.mounted) Navigator.pop(dCtx, true);
                  } catch (e) {
                    setS(() => error = '保存失败：$e');
                  }
                },
                child: const Text('保存预算'),
              ),
            ],
          );
        },
      ),
    );
    if (saved == true && context.mounted) {
      final label = selected == '总预算' ? '总预算' : '$selected 预算';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存 $month $label：¥${amountText.trim()}')),
      );
    }
  }

  // ---------- 作息：空态 / 睡眠 × 屏幕趋势 / 热力图 ----------

  Widget _buildEmptyMetricsCard(BuildContext context, {bool hadRecords = false, bool trackingOff = false}) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const Key('trends-metrics-empty'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('睡眠 × 屏幕联动趋势', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              hadRecords
                  ? '数据不足，暂无法绘制趋势：已录入的记录里没有有效的睡眠或屏幕时长（需大于 0）。'
                  : '暂无作息与屏幕记录，先在首页采集或录入几天数据吧',
              style: TextStyle(fontSize: 13, height: 1.5, color: cs.onSurfaceVariant),
            ),
            if (trackingOff) ...[
              const SizedBox(height: 6),
              Text(
                '作息与屏幕监测当前未开启，可在「我的」页打开「开启作息与屏幕监测」。',
                key: const Key('trends-sleep-disabled-hint'),
                style: TextStyle(fontSize: 12, height: 1.5, color: cs.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSleepDisabledHint(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: const Key('trends-sleep-disabled-hint'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(Icons.info_outline, size: 16, color: cs.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '作息与屏幕监测当前未开启，可在「我的」页打开「开启作息与屏幕监测」；以下为已录入的数据。',
              style: TextStyle(fontSize: 12, height: 1.45, color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMetricsCard(BuildContext context, List<Map<String, dynamic>> list) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const Key('trends-metrics-card'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('近 ${list.length} 天睡眠 vs 屏幕时长对比', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Wrap(
              spacing: 14,
              runSpacing: 6,
              children: [
                _dot(const Color(0xFF2B8CE6), '睡眠时长(h)'),
                _dot(const Color(0xFFF09A2E), '屏幕时长(h)'),
              ],
            ),
            if (list.length < 3) ...[
              const SizedBox(height: 6),
              Text(
                '目前仅有 ${list.length} 天有效记录，连续记录 3 天以上趋势会更清晰',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
            const SizedBox(height: 14),
            ...list.map((m) {
              final date = (m['metric_date']?.toString() ?? '');
              final shortDate = date.length >= 10 ? date.substring(5) : date;
              // 缺失值 → null → 文案「—」+ 空白轨道；真实 0 → 0.0h + 极小底条；两者不混用。
              final sleepMin = trendsMetricMinutes(m['sleep_duration_min']);
              final screenMin = trendsMetricMinutes(m['screen_time_min']);
              final sleepH = (sleepMin ?? 0) / 60.0;
              final screenH = (screenMin ?? 0) / 60.0;
              return Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(shortDate, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '睡眠 ${formatTrendsHours(sleepMin)} · 屏幕 ${formatTrendsHours(screenMin)}',
                            key: Key('trends-metric-value-$shortDate'),
                            textAlign: TextAlign.right,
                            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    _bar(sleepMin == null ? null : (sleepH / 10.0).clamp(0.0, 1.0).toDouble(), const Color(0xFF2B8CE6)),
                    const SizedBox(height: 3),
                    _bar(screenMin == null ? null : (screenH / 10.0).clamp(0.0, 1.0).toDouble(), const Color(0xFFF09A2E)),
                  ],
                ),
              );
            }),
          ],
        ),
      ),
    );
  }

  Widget _buildHeatmapCard(BuildContext context, List<Map<String, dynamic>> metrics) {
    final map = <String, int>{};
    for (final m in metrics) {
      final d = (m['metric_date'] ?? '').toString();
      final sleep = trendsMetricMinutes(m['sleep_duration_min']) ?? 0;
      final screen = trendsMetricMinutes(m['screen_time_min']) ?? 0;
      if (d.length >= 10) {
        map[d.substring(0, 10)] = sleep >= 420 ? 2 : ((sleep > 0 || screen > 0) ? 1 : 0);
      }
    }

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final days = List.generate(84, (i) {
      final dt = DateTime(today.year, today.month, today.day - (83 - i));
      final key =
          '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
      return map[key] ?? 0;
    });
    final totalRecorded = days.where((v) => v > 0).length;
    int streak = 0;
    for (int i = days.length - 1; i >= 0; i--) {
      if (days[i] > 0) {
        streak++;
      } else {
        break;
      }
    }

    if (totalRecorded == 0) return const SizedBox.shrink();
    return Card(
      key: const Key('trends-heatmap-card'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: Text('近 12 周作息打卡热力图', style: Theme.of(context).textTheme.titleMedium),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '连续 $streak 天 · 累计 $totalRecorded 天',
                    textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 14,
                crossAxisSpacing: 4,
                mainAxisSpacing: 4,
              ),
              itemCount: days.length,
              itemBuilder: (_, i) {
                final lv = days[i];
                final color = lv == 2
                    ? const Color(0xFF10B981)
                    : (lv == 1 ? const Color(0xFF93E5C5) : Colors.grey.withValues(alpha: 0.16));
                return Container(
                  decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(3)),
                );
              },
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 12,
              runSpacing: 6,
              children: [
                _dot(Colors.grey.withValues(alpha: 0.25), '无记录'),
                _dot(const Color(0xFF93E5C5), '已打卡'),
                _dot(const Color(0xFF10B981), '睡眠≥7h 达标'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // ---------- 专注：KPI / 7 日柱图 / 最近记录 ----------

  Widget _focusFigure(BuildContext context, String label, String value, {Key? valueKey}) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            key: valueKey,
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: cs.onSurface),
          ),
        ),
      ],
    );
  }

  Widget _buildFocusChart(BuildContext context, List<FocusDaySummary> days) {
    final cs = Theme.of(context).colorScheme;
    final today = days.last.day;
    final maxSeconds = days.fold<int>(0, (m, d) => d.seconds > m ? d.seconds : m);
    const weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    final summary = days.reversed
        .map((d) => '${d.day.month}月${d.day.day}日 ${formatTrendsDuration(d.seconds)}')
        .join('；');
    return Semantics(
      container: true,
      label: '近 7 天专注时长柱状图：$summary',
      child: ExcludeSemantics(
        child: SizedBox(
          key: const Key('trends-focus-chart'),
          height: 150,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (final d in days)
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        Text(
                          formatFocusCompact(d.seconds),
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 10,
                            color: d.seconds > 0 ? cs.onSurface : cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Expanded(
                          child: Align(
                            alignment: Alignment.bottomCenter,
                            child: FractionallySizedBox(
                              widthFactor: 0.55,
                              heightFactor: d.seconds <= 0
                                  ? 0.05
                                  : (maxSeconds <= 0
                                      ? 0.0
                                      : (d.seconds / maxSeconds).clamp(0.06, 1.0).toDouble()),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: d.seconds > 0 ? cs.primary : cs.surfaceContainerHighest,
                                  borderRadius: const BorderRadius.vertical(top: Radius.circular(4)),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 5),
                        Text(
                          weekdays[d.day.weekday - 1],
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: d.day == today ? FontWeight.w700 : FontWeight.w400,
                            color: d.day == today ? cs.primary : cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${d.day.month}/${d.day.day}',
                          maxLines: 1,
                          style: TextStyle(fontSize: 9.5, color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFocusSessionRow(BuildContext context, FocusSessionEntry s) {
    final cs = Theme.of(context).colorScheme;
    final t = s.startedAt;
    final hh = t.hour.toString().padLeft(2, '0');
    final mm = t.minute.toString().padLeft(2, '0');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Icon(Icons.timer_outlined, size: 16, color: cs.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.task.isEmpty ? '未命名专注' : s.task,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  '${t.month}/${t.day} $hh:$mm',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            formatTrendsDuration(s.seconds),
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurface),
          ),
        ],
      ),
    );
  }

  Widget _dot(Color c, String t) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 10, height: 10, decoration: BoxDecoration(color: c, shape: BoxShape.circle)),
          const SizedBox(width: 4),
          Text(t, style: const TextStyle(fontSize: 12)),
        ],
      );

  /// 作息柱条：缺失值（null）不填充，只留灰色轨道；真实 0 留极小底条；正数按比例填充。
  Widget _bar(double? ratio, Color c) {
    final r = ratio?.clamp(0.0, 1.0).toDouble();
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: Container(
        height: 8,
        color: Colors.grey.withValues(alpha: 0.15),
        alignment: Alignment.centerLeft,
        child: r == null
            ? const SizedBox.shrink()
            : FractionallySizedBox(
                widthFactor: r == 0 ? 0.02 : r,
                child: Container(color: c),
              ),
      ),
    );
  }
}

/// 三视图的承载：顶部是稳定的分段切换控件，下方三个视图全部保活（保留滚动位置、
/// 已加载的收支三图与错误状态），用 [Offstage] 只展示当前视图。
/// 隐藏视图仍在树里但会被 find 默认的 skipOffstage 跳过，也不会响应点击/语义。
class _TrendsBody extends StatefulWidget {
  const _TrendsBody({required this.page});

  final TrendsPage page;

  @override
  State<_TrendsBody> createState() => _TrendsBodyState();
}

class _TrendsBodyState extends State<_TrendsBody> {
  late TrendsView _view;

  @override
  void initState() {
    super.initState();
    _view = widget.page.initialView;
  }

  @override
  void didUpdateWidget(covariant _TrendsBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 只有外部显式换了进入视图才跟随；父级普通重建不打断用户当前选择。
    if (oldWidget.page.initialView != widget.page.initialView) {
      _view = widget.page.initialView;
    }
  }

  void _select(TrendsView view) {
    if (_view == view) return;
    setState(() => _view = view);
  }

  @override
  Widget build(BuildContext context) {
    final page = widget.page;
    return Column(
      children: [
        _buildSwitcher(context),
        Expanded(
          // 数据变化（refresh/notifyListeners）时三个视图都重建，切回时看到的是最新数据。
          child: AnimatedBuilder(
            animation: page.state,
            builder: (context, _) {
              return Stack(
                fit: StackFit.expand,
                children: [
                  _viewLayer(TrendsView.finance, page._buildFinanceView(context)),
                  _viewLayer(TrendsView.sleep, page._buildSleepView(context)),
                  _viewLayer(TrendsView.focus, page._buildFocusView(context)),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _viewLayer(TrendsView view, Widget child) {
    final active = _view == view;
    return Offstage(
      offstage: !active,
      child: TickerMode(
        enabled: active,
        child: KeyedSubtree(
          key: Key('trends-view-${view.name}'),
          child: child,
        ),
      ),
    );
  }

  Widget _buildSwitcher(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 2),
      child: Container(
        key: const Key('trends-view-switch'),
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            for (final view in TrendsView.values) Expanded(child: _buildTab(context, view)),
          ],
        ),
      ),
    );
  }

  Widget _buildTab(BuildContext context, TrendsView view) {
    final cs = Theme.of(context).colorScheme;
    final selected = _view == view;
    return Semantics(
      key: Key(view.tabKey),
      container: true,
      button: true,
      selected: selected,
      label: '${view.label}视图',
      hint: selected ? '当前已选中' : '切换到${view.label}视图',
      onTap: () => _select(view),
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Material(
          color: selected ? cs.surface : Colors.transparent,
          elevation: selected ? 1 : 0,
          shadowColor: Colors.black26,
          borderRadius: BorderRadius.circular(9),
          child: InkWell(
            borderRadius: BorderRadius.circular(9),
            onTap: () => _select(view),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(view.icon, size: 16, color: selected ? cs.primary : cs.onSurfaceVariant),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      view.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                        color: selected ? cs.primary : cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
