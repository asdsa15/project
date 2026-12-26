// ignore_for_file: deprecated_member_use
// 说明：根壳与现有页面仍使用 flutter/material，本页须与它们保持同一套 Material
// 类型（Theme / ScaffoldMessenger / Navigator 才能互通），故不改用 material_ui。
//
// 家庭公共周报页（v2.0）：按周（周一至周日，Asia/Shanghai）展示
// 公共支出与分摊、家务交接完成率、共同足迹增量（行程 / 回忆 / 照片）与本周亮点。

import 'package:flutter/material.dart';

import '../features/weekly_decisions/weekly_decisions_models.dart';
import '../features/weekly_decisions/weekly_decisions_page.dart';
import '../services/app_state.dart';
import '../services/v20_service.dart';
import '../theme/tokens.dart';
import '../widgets/common/app_async_view.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_section_title.dart';

class FamilyWeeklyPage extends StatefulWidget {
  const FamilyWeeklyPage({
    super.key,
    required this.state,
    this.service,
    this.now,
  });

  final AppState state;

  /// 测试注入；为 null 时用 `state.client` 的 baseUrl/apiKey 新建 [V20Service]。
  final V20Service? service;

  /// 当前时间（用于计算「本周」与相对周文案）；默认 `DateTime.now()`。
  final DateTime Function()? now;

  @override
  State<FamilyWeeklyPage> createState() => _FamilyWeeklyPageState();
}

class _FamilyWeeklyPageState extends State<FamilyWeeklyPage> {
  late final V20Service _service;
  late String _weekStart;
  V20FamilyWeekly? _report;
  bool _loading = true;
  String? _error;
  int _requestSeq = 0;

  DateTime get _now => (widget.now ?? DateTime.now)();
  String get _thisWeek => mondayOfShanghaiWeek(_now);

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? V20Service.fromClient(widget.state.client);
    _weekStart = mondayOfShanghaiWeek(_now);
    _fetch(_weekStart, initial: true);
  }

  void _toast(String msg) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _fetch(String weekStart, {bool initial = false}) async {
    final seq = ++_requestSeq;
    try {
      final report = await _service.getFamilyWeeklyReport(weekStart);
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _report = report;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || seq != _requestSeq) return;
      final msg = describeV20Error(e, fallback: '加载失败，请稍后重试');
      final keepShown =
          !initial && _report != null && _report!.weekStart == _weekStart;
      if (keepShown) {
        setState(() {
          _loading = false;
          _error = null;
        });
        _toast('刷新失败：$msg');
      } else {
        setState(() {
          _loading = false;
          _error = msg;
        });
      }
    }
  }

  void _goToWeek(String target) {
    if (target == _weekStart && _error == null) return;
    if (_loading) return;
    setState(() {
      _weekStart = target;
      _loading = true;
      _error = null;
    });
    _fetch(target);
  }

  void _retry() {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    _fetch(_weekStart);
  }

  Future<void> _refresh() async {
    if (_loading) return;
    await _fetch(_weekStart, initial: true);
  }

  String get _weekLabel {
    final diffWeeks = daysBetweenYmd(_thisWeek, _weekStart) ~/ 7;
    if (diffWeeks == 0) return '本周';
    if (diffWeeks == -1) return '上周';
    if (diffWeeks == 1) return '下周';
    return diffWeeks < 0 ? '${-diffWeeks} 周前' : '$diffWeeks 周后';
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    final hasCurrent = report != null && report.weekStart == _weekStart;

    return Scaffold(
      appBar: AppBar(title: const Text('家庭周报')),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          key: const ValueKey('family-weekly-list'),
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(kGapPage, kGapItem, kGapPage, 40),
          children: [
            _buildSwitcher(context),
            if (!hasCurrent && _loading)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: AppAsyncView(
                  loading: true,
                  error: null,
                  isEmpty: false,
                  onRetry: null,
                  emptyBuilder: (_) => const SizedBox.shrink(),
                  child: const SizedBox.shrink(),
                ),
              )
            else if (!hasCurrent && _error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: AppAsyncView(
                  loading: false,
                  error: _error,
                  isEmpty: false,
                  onRetry: _retry,
                  emptyBuilder: (_) => const SizedBox.shrink(),
                  child: const SizedBox.shrink(),
                ),
              )
            else if (hasCurrent)
              ..._buildReport(context, report)
            else
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: AppAsyncView(
                  loading: false,
                  error: _error ?? '加载失败，请稍后重试',
                  isEmpty: false,
                  onRetry: _retry,
                  emptyBuilder: (_) => const SizedBox.shrink(),
                  child: const SizedBox.shrink(),
                ),
              ),
            // E3 · 周报末尾：家庭作用域的「本周还要决定什么」内嵌区块
            // （原地处理 / 稍后提醒 / 本周忽略；不依赖 AI，不跳转到单独页面）。
            const SizedBox(height: 8),
            WeeklyDecisionsSection(
              key: const ValueKey('weekly-decisions-section-family'),
              state: widget.state,
              scope: WeeklyScope.family,
              now: widget.now,
            ),
          ],
        ),
      ),
    );
  }

  // ---- 周切换器 -----------------------------------------------------------

  Widget _buildSwitcher(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isThisWeek = _weekStart == _thisWeek;
    return AppCard(
      key: const ValueKey('weekly-week-switcher'),
      child: Column(
        children: [
          Row(
            children: [
              IconButton(
                key: const ValueKey('weekly-prev-week'),
                tooltip: '上一周',
                onPressed: _loading
                    ? null
                    : () => _goToWeek(shiftWeekStart(_weekStart, -1)),
                icon: const Icon(Icons.chevron_left),
              ),
              Expanded(
                child: Column(
                  children: [
                    Text(
                      '$_weekStart ~ ${weekEndYmd(_weekStart)}',
                      key: const ValueKey('weekly-week-range'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        height: 1.3,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$_weekLabel · 周一至周日（Asia/Shanghai）',
                      key: const ValueKey('weekly-week-label'),
                      textAlign: TextAlign.center,
                      style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              IconButton(
                key: const ValueKey('weekly-next-week'),
                tooltip: '下一周',
                onPressed: _loading
                    ? null
                    : () => _goToWeek(shiftWeekStart(_weekStart, 1)),
                icon: const Icon(Icons.chevron_right),
              ),
            ],
          ),
          if (!isThisWeek) ...[
            const SizedBox(height: 2),
            TextButton.icon(
              key: const ValueKey('weekly-back-to-this-week'),
              onPressed: _loading ? null : () => _goToWeek(_thisWeek),
              icon: const Icon(Icons.today_outlined, size: 16),
              label: const Text('回到本周'),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ---- 周报内容 -----------------------------------------------------------

  List<Widget> _buildReport(BuildContext context, V20FamilyWeekly report) {
    final cs = Theme.of(context).colorScheme;
    return [
      // 1. 公共支出与分摊
      const AppSectionTitle('公共支出与分摊'),
      if (report.sharedCount == 0 && report.byCategory.isEmpty)
        AppCard(
          padding: EdgeInsets.zero,
          child: AppEmptyState(
            key: const ValueKey('weekly-shared-empty'),
            compact: true,
            icon: Icons.payments_outlined,
            title: '本周暂无公共支出',
            message: '全家可见账单里还没有标记为「公共」的支出。',
          ),
        )
      else
        AppCard(
          key: const ValueKey('weekly-shared-card'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '本周公共支出',
                          style: kCaptionStyle.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            _money(report.sharedTotal),
                            key: const ValueKey('weekly-shared-total'),
                            style: kAmountStyle.copyWith(color: cs.onSurface),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  _tag(
                    context,
                    '${report.sharedCount} 笔',
                    key: const ValueKey('weekly-shared-count'),
                    primary: true,
                  ),
                ],
              ),
              if (report.splits.isNotEmpty) ...[
                const SizedBox(height: 10),
                Divider(height: 1, color: _dividerOf(cs)),
                const SizedBox(height: 10),
                Text(
                  '分摊明细',
                  style: kCaptionStyle.copyWith(
                    color: cs.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                for (var i = 0; i < report.splits.length; i++)
                  _amountRow(
                    context,
                    key: ValueKey('weekly-split-$i'),
                    label: _splitName(report.splits[i]),
                    amount: report.splits[i]['amount'],
                    shareOf: report.sharedTotal,
                    accent: cs.primary,
                  ),
              ],
              if (report.byCategory.isNotEmpty) ...[
                const SizedBox(height: 10),
                Divider(height: 1, color: _dividerOf(cs)),
                const SizedBox(height: 10),
                Text(
                  '分类明细',
                  style: kCaptionStyle.copyWith(
                    color: cs.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                for (var i = 0; i < report.byCategory.length; i++)
                  _amountRow(
                    context,
                    key: ValueKey('weekly-category-$i'),
                    label: _categoryName(report.byCategory[i]),
                    amount: report.byCategory[i]['amount'],
                    shareOf: report.sharedTotal,
                    accent: kSage,
                  ),
              ],
            ],
          ),
        ),

      // 2. 家务交接
      const AppSectionTitle('家务交接'),
      if (report.handoffsTotal == 0)
        AppCard(
          padding: EdgeInsets.zero,
          child: AppEmptyState(
            key: const ValueKey('weekly-handoffs-empty'),
            compact: true,
            icon: Icons.swap_horiz_outlined,
            title: '本周暂无家务交接',
            message: '家人之间发起、接受并完成的交接会在这里汇总完成率。',
          ),
        )
      else
        AppCard(
          key: const ValueKey('weekly-handoffs-card'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '交接完成率',
                          style: kCaptionStyle.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${report.completionPercent}%',
                          key: const ValueKey('weekly-completion-rate'),
                          style: kAmountStyle.copyWith(color: cs.onSurface),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        '${report.handoffsCompleted}/${report.handoffsTotal}',
                        key: const ValueKey('weekly-handoff-count'),
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: cs.onSurface,
                        ),
                      ),
                      Text(
                        '已完成 / 总数',
                        style: kCaptionStyle.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  key: const ValueKey('weekly-completion-bar'),
                  value: report.safeCompletionRate,
                  minHeight: 8,
                  backgroundColor: _mutedOf(cs),
                  color: kSage,
                ),
              ),
              if (report.handoffByStatus.isNotEmpty) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final status in kHandoffStatuses)
                      if ((report.handoffByStatus[status] ?? 0) > 0)
                        _tag(
                          context,
                          '${kHandoffStatusLabels[status] ?? status} ${report.handoffByStatus[status]}',
                          key: ValueKey('weekly-handoff-status-$status'),
                        ),
                  ],
                ),
              ],
            ],
          ),
        ),

      // 3. 共同足迹增量
      const AppSectionTitle('共同足迹增量'),
      AppCard(
        key: const ValueKey('weekly-footprint-card'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: _StatTile(
                    key: const ValueKey('weekly-footprint-trips'),
                    icon: Icons.luggage_outlined,
                    label: '新增行程',
                    value: '+${report.newTrips}',
                    color: cs.primary,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _StatTile(
                    key: const ValueKey('weekly-footprint-memories'),
                    icon: Icons.auto_stories_outlined,
                    label: '新增回忆',
                    value: '+${report.newMemories}',
                    color: kSage,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _StatTile(
                    key: const ValueKey('weekly-footprint-photos'),
                    icon: Icons.photo_library_outlined,
                    label: '新增照片',
                    value: '+${report.newPhotos}',
                    color: kMist,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (report.cities.isNotEmpty) ...[
              Text(
                '本周足迹城市',
                style: kCaptionStyle.copyWith(
                  color: cs.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (var i = 0; i < report.cities.length; i++)
                    _tag(
                      context,
                      report.cities[i],
                      key: ValueKey('weekly-city-$i'),
                      icon: Icons.place_outlined,
                    ),
                ],
              ),
            ] else
              Text(
                '本周暂无新增足迹城市',
                style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
              ),
            if (report.newTrips == 0 &&
                report.newMemories == 0 &&
                report.newPhotos == 0) ...[
              const SizedBox(height: 6),
              Text(
                '这一周还没有新增的行程、回忆或照片。',
                style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),

      // 4. 本周亮点（服务端生成）
      if (report.highlights.isNotEmpty) ...[
        const AppSectionTitle('本周亮点'),
        AppCard(
          key: const ValueKey('weekly-highlights-card'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < report.highlights.length; i++)
                Padding(
                  key: ValueKey('weekly-highlight-$i'),
                  padding: EdgeInsets.only(
                    bottom: i == report.highlights.length - 1 ? 0 : 8,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        margin: const EdgeInsets.only(top: 6),
                        decoration: BoxDecoration(
                          color: cs.primary,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          report.highlights[i],
                          style: kCaptionStyle.copyWith(
                            color: cs.onSurface,
                            fontSize: 13,
                            fontWeight: FontWeight.w400,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],

      Padding(
        padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
        child: Text(
          '统计区间 ${report.weekStart} ~ ${report.weekEnd}（周一至周日，Asia/Shanghai），只包含全家可见的公共记录。',
          style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
        ),
      ),
    ];
  }

  String _splitName(Map<String, dynamic> split) {
    final name = split['name']?.toString().trim() ?? '';
    return name.isEmpty ? '未命名成员' : name;
  }

  String _categoryName(Map<String, dynamic> row) {
    final category = row['category']?.toString().trim() ?? '';
    return category.isEmpty ? '未分类' : category;
  }

  Widget _amountRow(
    BuildContext context, {
    Key? key,
    required String label,
    required dynamic amount,
    required double shareOf,
    required Color accent,
  }) {
    final cs = Theme.of(context).colorScheme;
    final value = _toDouble(amount);
    final ratio = shareOf > 0 ? (value / shareOf).clamp(0.0, 1.0) : 0.0;
    return Padding(
      key: key,
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: cs.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                _money(value),
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurface,
                ),
              ),
              if (shareOf > 0) ...[
                const SizedBox(width: 8),
                SizedBox(
                  width: 42,
                  child: Text(
                    '${(ratio * 100).round()}%',
                    textAlign: TextAlign.right,
                    style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: ratio,
              minHeight: 4,
              backgroundColor: _mutedOf(cs),
              color: accent,
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 小组件
// ---------------------------------------------------------------------------

class _StatTile extends StatelessWidget {
  const _StatTile({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    required this.color,
  });

  final IconData icon;
  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      decoration: BoxDecoration(
        color: _mutedOf(cs),
        borderRadius: BorderRadius.circular(kRadiusControl),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: color),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                height: 1.2,
                color: cs.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Widget _tag(
  BuildContext context,
  String text, {
  Key? key,
  IconData? icon,
  bool primary = false,
}) {
  final cs = Theme.of(context).colorScheme;
  final fg = primary ? cs.onPrimaryContainer : cs.onSurfaceVariant;
  final bg = primary ? cs.primaryContainer : _mutedOf(cs);
  return Container(
    key: key,
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(10),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(icon, size: 13, color: fg),
          const SizedBox(width: 3),
        ],
        Flexible(
          child: Text(
            text,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              height: 1.3,
              color: fg,
            ),
          ),
        ),
      ],
    ),
  );
}

double _toDouble(dynamic v) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? 0;
  return 0;
}

/// 金额（元）→ `¥1,234.50`。
String _money(dynamic raw) {
  final v = _toDouble(raw);
  final fixed = v.abs().toStringAsFixed(2);
  final parts = fixed.split('.');
  final digits = parts[0];
  final buf = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buf.write(',');
    buf.write(digits[i]);
  }
  return '${v < 0 ? '-' : ''}¥$buf.${parts[1]}';
}

Color _mutedOf(ColorScheme cs) => cs.surfaceContainerHigh;

Color _dividerOf(ColorScheme cs) =>
    cs.brightness == Brightness.dark ? cs.outlineVariant : kDividerLight;
