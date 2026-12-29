import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../utils/duplicate_fingerprint.dart';

import 'package:url_launcher/url_launcher.dart';

import '../services/ai_boundary_guard.dart';
import '../services/app_state.dart';
import '../services/capture_health.dart';
import '../services/outbox.dart';
import '../services/payment_inbox_service.dart';
import '../services/vision_preprocess_service.dart';
import '../utils/todo_group.dart';
import '../services/native_bridge.dart';
import '../services/voice_input_service.dart';
import '../theme/tokens.dart';
import '../utils/ledger_aa.dart' show decodeAaSplit;
import '../utils/ledger_duplicates.dart';
import '../widgets/txn_rule_preview_dialog.dart';
import '../widgets/voice_assist_text_field.dart';
import '../utils/inbox_organize.dart';
import '../utils/period.dart';
import '../widgets/common/common.dart';
import '../widgets/auto_record_guide_entry.dart';
import '../widgets/ledger_seven_day_chart.dart';
import '../widgets/todo_formatters.dart';
import 'aa_settlement_page.dart';
import 'auto_record_guide_page.dart';
import 'recurring_page.dart';
import 'family_hub_page.dart';
import 'handoffs_page.dart';
import 'payment_inbox_page.dart';
import 'personal_extras_page.dart';
import 'cash_calendar_page.dart';
import '../widgets/attention_strip.dart';
import '../widgets/action_links.dart';
import 'life_planner/trip_import_page.dart';
import 'health_page.dart';
import 'reconcile_page.dart';
import 'ledger_date_page.dart';
import 'ledger_search_page.dart';
import 'txn_detail_page.dart';
import '../utils/ledger_search_query.dart';
import 'reimbursements_page.dart';
import 'wishlist_page.dart';
import 'life_planner/bill_import_page.dart';
import 'life_planner/budget_period_page.dart';
import 'life_planner/life_planner_page.dart';
import 'recycle_bin_page.dart' show recycleResourceLabel;

const List<String> kExpenseCategories = [
  '餐饮',
  '交通',
  '购物',
  '日用',
  '娱乐',
  '医疗',
  '住房',
  '工资',
  '其他',
];

enum _LedgerPeriodMode {
  day('按日'),
  week('按周'),
  month('按月'),
  custom('自定义'),
  all('全部');

  const _LedgerPeriodMode(this.label);
  final String label;
}

/// Tab 2：行动与私人记账（合并待办 / 个人私密记账 / 目标 / 收集箱 + 下拉快捷菜单 + AI 拍图识账）
class ActionPage extends StatefulWidget {
  final AppState state;
  final VoidCallback? onOpenDrawer;

  /// v1.8.1：全局搜索直达 —— 初始 Tab（0=待办 1=记账 2=目标 3=收集箱）。
  final int initialTab;

  /// v1.8.1：全局搜索直达 —— 需要滚动并高亮的条目 id（待办/账单/收集箱）。
  final String? highlightId;

  /// v1.8.1：桌面小组件「记一笔」深链 —— 每次递增即自动弹出记一笔弹窗（0 表示不触发）。
  final int addTransactionSignal;

  /// F2：分享入箱提示「查看」—— 每次递增即切到收集箱并定位刚保存的条目。
  final int inboxOpenSignal;

  /// v1.9 O7：自动记账健康横幅的检查服务（测试注入用；缺省使用真实原生服务）。
  final CaptureHealthService? healthBannerService;

  /// 仅测试注入：本机 OCR 预检替身；为空时使用真实端侧 OCR。
  final VisionPreprocessService? preprocessService;

  /// F2：快速录入语音的共享服务（测试注入用；为空时由语音输入组件自行创建）。
  final VoiceInputService? voiceService;
  const ActionPage({
    super.key,
    required this.state,
    this.onOpenDrawer,
    this.initialTab = 0,
    this.highlightId,
    this.addTransactionSignal = 0,
    this.inboxOpenSignal = 0,
    this.healthBannerService,
    this.preprocessService,
    this.voiceService,
  });

  @override
  State<ActionPage> createState() => _ActionPageState();
}

class _ActionPageState extends State<ActionPage> {
  int _tab = 0; // 0=待办, 1=私人记账, 2=目标, 3=收集箱
  final GlobalKey _highlightAnchorKey = GlobalKey();
  bool _highlightScrollScheduled = false;
  final ScrollController _inboxScrollCtrl = ScrollController();
  String? _activeHighlightId;
  int _highlightToken = 0;
  bool _inboxRevealActive = false;
  final _picker = ImagePicker();
  late final VisionPreprocessService _preprocess =
      widget.preprocessService ?? VisionPreprocessService();
  bool _recognizing = false;
  bool _importing = false;
  // v1.7：待办过滤 / 已完成折叠 / 完成按钮防重复，记账筛选，收集箱操作防重复。
  DateTime? _todoDate;

  Widget _week(DateTime now, List<Map<String, dynamic>> todos) {
    final cs = Theme.of(context).colorScheme;
    final monday = DateTime(now.year, now.month, now.day - now.weekday + 1);
    return Row(
      children: List.generate(7, (i) {
        final d = DateUtils.addDaysToDate(monday, i);
        final active = DateUtils.isSameDay(_todoDate, d);
        final today = DateUtils.isSameDay(now, d);
        final count = todos
            .where(
              (t) => DateUtils.isSameDay(
                d,
                DateTime.tryParse('${t['due_date']}')?.toLocal(),
              ),
            )
            .length;
        return Expanded(
          child: Material(
            color: active
                ? cs.primary
                : today
                ? cs.primaryContainer
                : Colors.transparent,
            borderRadius: BorderRadius.circular(15),
            child: InkWell(
              onTap: () => setState(() => _todoDate = active ? null : d),
              child: Semantics(
                selected: active,
                label: '${d.month}月${d.day}日，$count 项',
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Column(
                    children: [
                      Text(
                        today ? '今' : '一二三四五六日'[i],
                        style: TextStyle(
                          fontSize: 11,
                          color: active
                              ? cs.onPrimary
                              : today
                              ? cs.onPrimaryContainer
                              : cs.onSurfaceVariant,
                        ),
                      ),
                      Text(
                        '${d.day}',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: active
                              ? cs.onPrimary
                              : today
                              ? cs.onPrimaryContainer
                              : cs.onSurface,
                        ),
                      ),
                      CircleAvatar(
                        radius: 2,
                        backgroundColor: count == 0
                            ? Colors.transparent
                            : active
                            ? cs.onPrimary
                            : cs.primary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      }),
    );
  }

  bool _hideTotals = false;
  String _todoFilter = 'all'; // all / open / done
  bool _showCompleted = false;
  final Set<String> _todoBusy = <String>{};
  String _ledgerFilter = 'all'; // all / expense / income
  // v2.2 P1：记账页常驻搜索（备注 / 分类 / 对方 / 金额），与筛选同源作用于列表与汇总。
  final TextEditingController _ledgerSearchCtrl = TextEditingController();
  String _ledgerQuery = '';
  final Set<String> _inboxBusy = <String>{};

  /// 收集箱整理筛选；null 表示按「待整理优先」的默认规则自动选择。
  InboxOrganizeStatus? _inboxFilter;
  // v1.9 O7：记账页「待核对」横幅点击后滚动到待确认分区。
  final GlobalKey _pendingAnchorKey = GlobalKey();
  final ScrollController _ledgerScrollCtrl = ScrollController();
  // v2.0：待核对批量确认防重复。
  bool _confirmAllBusy = false;
  // v2.5.4：近7日柱状图内联选中日期（替代底部黑框 SnackBar）与按日期折叠展开状态。
  DailyExpensePoint? _selectedSevenDay;
  final Set<String> _expandedLedgerDays = <String>{};
  bool _todayCollapsed = false;
  // v2.5.5：记账周期切换（按日 / 按周 / 按月 / 自定义 / 全部）与锚点日期翻页。
  _LedgerPeriodMode _ledgerPeriod = _LedgerPeriodMode.month;
  DateTime _ledgerAnchor = DateTime.now();
  // v2.5.7：自定义日期范围（默认最近 7 天，可快捷选近 7/15/30/90 天或任意起止日历范围）。
  // 账本优化 Phase 1：归属分段（all/family/personal）、30 条游标窗口续拉与服务端预聚合汇总缓存。
  String _ledgerScope = 'all';
  int _ledgerPageLimit = 30;
  int _lastLedgerVisibleCount = 0;
  Map<String, dynamic>? _serverLedgerSummary;
  String _serverLedgerSummaryKey = '';
  int _ledgerSummarySeq = 0;

  DateTimeRange _customRange = DateTimeRange(
    start: DateTime(
      DateTime.now().year,
      DateTime.now().month,
      DateTime.now().day,
    ).subtract(const Duration(days: 6)),
    end: DateTime(
      DateTime.now().year,
      DateTime.now().month,
      DateTime.now().day,
    ),
  );

  Future<void> _showCustomRangeSheet() async {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);
    final cs = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '选择自定义统计天数 / 日期范围',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final days in const [3, 7, 15, 30, 60, 90])
                    ActionChip(
                      label: Text('近 $days 天'),
                      onPressed: () {
                        setState(() {
                          _customRange = DateTimeRange(
                            start: todayStart.subtract(
                              Duration(days: days - 1),
                            ),
                            end: todayStart,
                          );
                          _ledgerPeriod = _LedgerPeriodMode.custom;
                          _selectedSevenDay = null;
                        });
                        Navigator.pop(ctx);
                      },
                    ),
                ],
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  icon: const Icon(Icons.date_range_rounded, size: 18),
                  label: const Text('自选起止日期（日历选择）'),
                  onPressed: () async {
                    Navigator.pop(ctx);
                    final picked = await showDateRangePicker(
                      context: context,
                      firstDate: DateTime(2018, 1, 1),
                      lastDate: DateTime(now.year + 2, 12, 31),
                      initialDateRange: _customRange,
                      helpText: '选择记账统计起止日期',
                      saveText: '确定',
                    );
                    if (picked != null && mounted) {
                      setState(() {
                        _customRange = DateTimeRange(
                          start: DateTime(
                            picked.start.year,
                            picked.start.month,
                            picked.start.day,
                          ),
                          end: DateTime(
                            picked.end.year,
                            picked.end.month,
                            picked.end.day,
                          ),
                        );
                        _ledgerPeriod = _LedgerPeriodMode.custom;
                        _selectedSevenDay = null;
                      });
                    }
                  },
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '当前范围：${appFormatYmd(_customRange.start)} 至 ${appFormatYmd(_customRange.end)}（共 ${_customRange.end.difference(_customRange.start).inDays + 1} 天）',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _shiftLedgerAnchor(int delta) {
    setState(() {
      _selectedSevenDay = null;
      final a = _ledgerAnchor;
      switch (_ledgerPeriod) {
        case _LedgerPeriodMode.day:
          _ledgerAnchor = DateTime(a.year, a.month, a.day + delta);
        case _LedgerPeriodMode.week:
          _ledgerAnchor = DateTime(a.year, a.month, a.day + delta * 7);
        case _LedgerPeriodMode.month:
          _ledgerAnchor = DateTime(a.year, a.month + delta, 1);
        case _LedgerPeriodMode.custom:
          final span =
              _customRange.end.difference(_customRange.start).inDays + 1;
          _customRange = DateTimeRange(
            start: _customRange.start.add(Duration(days: delta * span)),
            end: _customRange.end.add(Duration(days: delta * span)),
          );
        case _LedgerPeriodMode.all:
          break;
      }
    });
  }

  ({
    DateTime? start,
    DateTime? end,
    String title,
    String metricLabel,
    bool isCurrent,
  })
  _ledgerPeriodWindow(DateTime todayStart) {
    final anchorDay = DateTime(
      _ledgerAnchor.year,
      _ledgerAnchor.month,
      _ledgerAnchor.day,
    );
    switch (_ledgerPeriod) {
      case _LedgerPeriodMode.day:
        final isToday = anchorDay == todayStart;
        final prefix = anchorDay.year == todayStart.year
            ? ''
            : '${anchorDay.year}年';
        return (
          start: anchorDay,
          end: anchorDay.add(const Duration(days: 1)),
          title:
              '$prefix${anchorDay.month}月${anchorDay.day}日${isToday ? ' · 今天' : ''}',
          metricLabel: isToday
              ? '今日支出'
              : '${anchorDay.month}/${anchorDay.day} 支出',
          isCurrent: isToday,
        );
      case _LedgerPeriodMode.week:
        final monday = anchorDay.subtract(
          Duration(days: anchorDay.weekday - 1),
        );
        final sunday = monday.add(const Duration(days: 6));
        final thisMonday = todayStart.subtract(
          Duration(days: todayStart.weekday - 1),
        );
        final isThisWeek = monday == thisMonday;
        return (
          start: monday,
          end: monday.add(const Duration(days: 7)),
          title:
              '${monday.month}/${monday.day} - ${sunday.month}/${sunday.day}${isThisWeek ? ' · 本周' : ''}',
          metricLabel: isThisWeek ? '本周支出' : '该周支出',
          isCurrent: isThisWeek,
        );
      case _LedgerPeriodMode.month:
        final start = DateTime(anchorDay.year, anchorDay.month, 1);
        final end = DateTime(anchorDay.year, anchorDay.month + 1, 1);
        final isThisMonth =
            anchorDay.year == todayStart.year &&
            anchorDay.month == todayStart.month;
        return (
          start: start,
          end: end,
          title:
              '${anchorDay.year}年${anchorDay.month}月${isThisMonth ? ' · 本月' : ''}',
          metricLabel: isThisMonth ? '本月支出' : '${anchorDay.month}月支出',
          isCurrent: isThisMonth,
        );
      case _LedgerPeriodMode.custom:
        final s = DateTime(
          _customRange.start.year,
          _customRange.start.month,
          _customRange.start.day,
        );
        final e = DateTime(
          _customRange.end.year,
          _customRange.end.month,
          _customRange.end.day,
        );
        final days = e.difference(s).inDays + 1;
        return (
          start: s,
          end: e.add(const Duration(days: 1)),
          title: '${s.month}/${s.day} - ${e.month}/${e.day}（共$days天）',
          metricLabel: '区间支出（$days天）',
          isCurrent: e == todayStart,
        );
      case _LedgerPeriodMode.all:
        return (
          start: null,
          end: null,
          title: '全部历史账本',
          metricLabel: '累计支出',
          isCurrent: true,
        );
    }
  }

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab.clamp(0, 3);
    _activeHighlightId = widget.highlightId;
    if (widget.inboxOpenSignal > 0) {
      _tab = 3;
      _inboxFilter = null;
    }
    if (widget.addTransactionSignal > 0) _scheduleAddTransactionDialog();
    widget.state.addListener(_onStateChanged);
    unawaited(widget.state.syncDuplicateIgnores());
    _ledgerScrollCtrl.addListener(_onLedgerScroll);
  }

  void _onLedgerScroll() {
    if (!mounted || _tab != 1 || !_ledgerScrollCtrl.hasClients) return;
    final pos = _ledgerScrollCtrl.position;
    if (pos.extentAfter < 280 && _ledgerPageLimit < _lastLedgerVisibleCount) {
      setState(() => _ledgerPageLimit += 30);
    }
  }

  String get _ledgerSummaryWindowKey {
    final w = _ledgerPeriodWindow(DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day));
    return '${_ledgerPeriod.name}|${w.start?.toIso8601String() ?? ''}|${w.end?.toIso8601String() ?? ''}|$_ledgerScope';
  }

  Future<void> _refreshServerLedgerSummary() async {
    final s = widget.state;
    if (!s.isConfigured) return;
    final key = _ledgerSummaryWindowKey;
    if (key == _serverLedgerSummaryKey && _serverLedgerSummary != null) return;
    final seq = ++_ledgerSummarySeq;
    final w = _ledgerPeriodWindow(DateTime(DateTime.now().year, DateTime.now().month, DateTime.now().day));
    try {
      final res = await s.client.getLedgerSummary(
        from: w.start?.toUtc().toIso8601String(),
        to: w.end?.toUtc().toIso8601String(),
        scope: _ledgerScope,
      );
      if (!mounted || seq != _ledgerSummarySeq) return;
      setState(() {
        _serverLedgerSummary = res;
        _serverLedgerSummaryKey = key;
      });
    } catch (_) {
      // 服务端汇总不可用时保持本地统计，主列表不受阻断
    }
  }

  String _ledgerCapsuleLabel() {
    String two(int v) => v.toString().padLeft(2, '0');
    switch (_ledgerPeriod) {
      case _LedgerPeriodMode.month:
        return '${_ledgerAnchor.month}月 ▾';
      case _LedgerPeriodMode.day:
        return '${two(_ledgerAnchor.month)}/${two(_ledgerAnchor.day)} ▾';
      case _LedgerPeriodMode.week:
        final mon = _ledgerAnchor.subtract(Duration(days: _ledgerAnchor.weekday - 1));
        final sun = mon.add(const Duration(days: 6));
        return '${two(mon.month)}/${two(mon.day)}–${two(sun.month)}/${two(sun.day)} ▾';
      case _LedgerPeriodMode.custom:
        return '${two(_customRange.start.month)}/${two(_customRange.start.day)}–${two(_customRange.end.month)}/${two(_customRange.end.day)} ▾';
      case _LedgerPeriodMode.all:
        return '全部历史 ▾';
    }
  }

  void _applyLedgerDateSelection(LedgerDateSelection sel) {
    setState(() {
      _selectedSevenDay = null;
      _ledgerPageLimit = 30;
      switch (sel.mode) {
        case 'month':
          _ledgerPeriod = _LedgerPeriodMode.month;
          _ledgerAnchor = DateTime(sel.anchor.year, sel.anchor.month, 1);
        case 'day':
          _ledgerPeriod = _LedgerPeriodMode.day;
          _ledgerAnchor = DateTime(sel.anchor.year, sel.anchor.month, sel.anchor.day);
        case 'custom':
          _ledgerPeriod = _LedgerPeriodMode.custom;
          if (sel.range != null) {
            _customRange = DateTimeRange(start: sel.range!.start, end: sel.range!.end);
          }
        case 'all':
          _ledgerPeriod = _LedgerPeriodMode.all;
      }
    });
    unawaited(_refreshServerLedgerSummary());
  }

  Future<void> _openLedgerDatePage(AppState s) async {
    final sel = await Navigator.push<LedgerDateSelection>(
      context,
      MaterialPageRoute(
        builder: (_) => LedgerDatePage(
          state: s,
          initialAnchor: _ledgerAnchor,
          initialMode: _ledgerPeriod.name,
          initialRange: _customRange,
        ),
      ),
    );
    if (sel != null && mounted) _applyLedgerDateSelection(sel);
  }

  void _openLedgerSearchPage(AppState s) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => LedgerSearchPage(
          state: s,
          initialScope: _ledgerScope,
          onEditTransaction: (tx) => _addTransactionDialog(editing: tx),
          onDeleteTransaction: (tx) => _deleteTransaction(s, tx),
        ),
      ),
    );
  }

  Future<void> _openTxnDetail(AppState s, Map<String, dynamic> tx) async {
    await Navigator.push<Map<String, dynamic>>(
      context,
      MaterialPageRoute(
        builder: (_) => TxnDetailPage(
          transaction: tx,
          state: s,
          onEdit: (t) async {
            await _addTransactionDialog(editing: t);
          },
          onDelete: (t) async {
            await _deleteTransaction(s, t);
          },
        ),
      ),
    );
    if (!mounted) return;
    setState(() {});
  }

  Widget _buildLedgerTwoRowHeader(AppState s) {
    final cs = Theme.of(context).colorScheme;
    final isLight = Theme.of(context).brightness == Brightness.light;
    final fg = isLight ? const Color(0xFF171A22) : cs.onSurface;
    final pendingTotal = s.pendingReviewCount;
    return Container(
      decoration: BoxDecoration(
        color: isLight ? Colors.white : cs.surface,
        border: Border(bottom: BorderSide(color: const Color(0xFFEBEDF2).withValues(alpha: isLight ? 1 : 0.25))),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 2, 12, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '账本',
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: fg),
                  ),
                ),
                _ledgerHeaderIcon(
                  key: const ValueKey('ledger-header-search'),
                  tooltip: '搜索账单',
                  icon: Icons.search_rounded,
                  onTap: () => _openLedgerSearchPage(s),
                  fg: fg,
                ),
                const SizedBox(width: 8),
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    _ledgerHeaderIcon(
                      key: const ValueKey('ledger-header-reconcile'),
                      tooltip: '核对与导入',
                      icon: Icons.check_circle_outline_rounded,
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute<void>(builder: (_) => ReconcilePage(state: s)),
                      ),
                      fg: fg,
                    ),
                    if (pendingTotal > 0)
                      Positioned(
                        top: -3,
                        right: -4,
                        child: IgnorePointer(
                          child: Container(
                            constraints: const BoxConstraints(minWidth: 15, minHeight: 15),
                            padding: const EdgeInsets.symmetric(horizontal: 3),
                            decoration: BoxDecoration(
                              color: const Color(0xFFE11D48),
                              borderRadius: BorderRadius.circular(99),
                            ),
                            alignment: Alignment.center,
                            child: Text(
                              pendingTotal > 99 ? '99+' : '$pendingTotal',
                              maxLines: 1,
                              style: const TextStyle(fontSize: 9, color: Colors.white, fontWeight: FontWeight.w700),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
            child: Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: InkWell(
                      key: const ValueKey('ledger-period-capsule'),
                      borderRadius: BorderRadius.circular(999),
                      onTap: () => unawaited(_openLedgerDatePage(s)),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                        decoration: BoxDecoration(
                          color: isLight ? const Color(0xFFE8EEFC) : cs.primaryContainer,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          _ledgerCapsuleLabel(),
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: isLight ? const Color(0xFF1D4ED8) : cs.onPrimaryContainer,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 150,
                  child: Container(
                    height: 32,
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(
                      color: isLight ? const Color(0xFFE9ECF3) : cs.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      children: [
                        for (final entry in const [('all', '全部'), ('family', '家庭'), ('personal', '个人')])
                          Expanded(
                            child: InkWell(
                              key: ValueKey('ledger-scope-${entry.$1}'),
                              borderRadius: BorderRadius.circular(999),
                              onTap: () {
                                setState(() {
                                  _ledgerScope = entry.$1;
                                  _ledgerPageLimit = 30;
                                });
                                unawaited(_refreshServerLedgerSummary());
                              },
                              child: Container(
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: _ledgerScope == entry.$1 ? Colors.white : Colors.transparent,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  entry.$2,
                                  maxLines: 1,
                                  softWrap: false,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: _ledgerScope == entry.$1
                                        ? (isLight ? const Color(0xFF1D4ED8) : cs.primary)
                                        : (isLight ? const Color(0xFF6B7280) : cs.onSurfaceVariant),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _ledgerHeaderIcon({
    required Key key,
    required String tooltip,
    required IconData icon,
    required VoidCallback onTap,
    required Color fg,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: key,
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Tooltip(
          message: tooltip,
          child: SizedBox(
            width: 33,
            height: 33,
            child: Icon(icon, size: 21, color: fg),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    _highlightToken++;
    _ledgerScrollCtrl.dispose();
    _ledgerSearchCtrl.dispose();
    _inboxScrollCtrl.dispose();
    super.dispose();
  }

  /// v2.1 P1-B §8 D：根部不再监听 AppState，本页自行订阅（待办/记账/目标/收集箱数据刷新）。
  void _onStateChanged() {
    if (!mounted) return;
    setState(() {});
    _checkInboxHighlightStillExists();
  }

  @override
  void didUpdateWidget(covariant ActionPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.state, widget.state)) {
      oldWidget.state.removeListener(_onStateChanged);
      widget.state.addListener(_onStateChanged);
    }
    if (oldWidget.initialTab != widget.initialTab) {
      _tab = widget.initialTab.clamp(0, 3);
    }
    if (oldWidget.highlightId != widget.highlightId) {
      _activeHighlightId = widget.highlightId;
      _highlightScrollScheduled = false;
      _highlightToken++;
      _inboxRevealActive = false;
    }
    if (oldWidget.addTransactionSignal != widget.addTransactionSignal &&
        widget.addTransactionSignal > 0) {
      _scheduleAddTransactionDialog();
    }
    if (oldWidget.inboxOpenSignal != widget.inboxOpenSignal &&
        widget.inboxOpenSignal > 0) {
      // 每次「查看」都重新开始：回到收集箱、清掉之前选的筛选（解析时会
      // 自动选中目标条目所在的桶），重置高亮/滚动调度并重新定位。
      _tab = 3;
      _inboxFilter = null;
      _activeHighlightId = widget.highlightId;
      _highlightScrollScheduled = false;
      _highlightToken++;
      _inboxRevealActive = false;
      _scheduleHighlightReveal();
    }
  }

  void _scheduleAddTransactionDialog() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _addTransactionDialog();
    });
  }

  void _scheduleHighlightReveal() {
    final id = _activeHighlightId;
    if (id == null || _highlightScrollScheduled) return;
    _highlightScrollScheduled = true;
    final token = ++_highlightToken;
    if (_tab == 3) _inboxRevealActive = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || token != _highlightToken) return;
      if (_tab == 3) {
        unawaited(_revealInboxItem(id, token));
      } else {
        _revealAnchorOnce();
      }
    });
  }

  void _revealAnchorOnce() {
    final ctx = _highlightAnchorKey.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      alignment: 0.25,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  bool _inboxHasItem(String id) =>
      widget.state.inbox.any((item) => item['id']?.toString() == id);

  /// 等待真正的下一帧：post-frame 回调里 `endOfFrame` 可能在当前帧末尾就完成，
  /// 会导致连续 jumpTo 跳过尚未构建的懒加载条目。
  Future<void> _waitNextFrame() {
    final completer = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!completer.isCompleted) completer.complete();
    });
    WidgetsBinding.instance.scheduleFrame();
    return completer.future;
  }

  /// 定位收集箱条目：清掉挡住目标的显式筛选，再从列表顶部逐屏滚动，直到懒
  /// 构建的条目真正挂载（拿到 GlobalKey context）后再确保其可见。
  Future<void> _revealInboxItem(String id, int token) async {
    if (!mounted || token != _highlightToken) return;
    if (!_inboxHasItem(id)) {
      _clearMissingInboxHighlight(id, token);
      return;
    }
    // 高亮目标不在当前显式筛选的桶里时清掉筛选；此时筛选解析会优先选目标
    // 所在桶，而不是默认的“待整理”。
    final buckets = partitionInboxItems(widget.state.inbox);
    final chosen = _inboxFilter;
    if (chosen != null &&
        !buckets[chosen]!.any((it) => it['id']?.toString() == id)) {
      _inboxFilter = null;
      if (!mounted || token != _highlightToken) return;
      setState(() {});
      await _waitNextFrame();
      if (!mounted || token != _highlightToken) return;
    }
    // 每次都从顶部开始扫描，避免上一次停留的位置影响本次定位。
    if (_inboxScrollCtrl.hasClients && _inboxScrollCtrl.offset != 0) {
      _inboxScrollCtrl.jumpTo(0);
    }
    await _waitNextFrame();
    while (mounted && token == _highlightToken) {
      if (!_inboxHasItem(id)) {
        _clearMissingInboxHighlight(id, token);
        return;
      }
      final ctx = _highlightAnchorKey.currentContext;
      if (ctx != null) {
        await Scrollable.ensureVisible(
          ctx,
          alignment: 0.25,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
        return;
      }
      if (!_inboxScrollCtrl.hasClients) return;
      final pos = _inboxScrollCtrl.position;
      if (pos.pixels >= pos.maxScrollExtent - 0.5) {
        // 已滚到底：不再悬挂滚动或高亮，按通用缺失提示收尾。
        _clearMissingInboxHighlight(id, token);
        return;
      }
      final step = (pos.viewportDimension * 0.8).clamp(160.0, 600.0);
      final next = (pos.pixels + step).clamp(0.0, pos.maxScrollExtent);
      if (next <= pos.pixels + 0.5) {
        _clearMissingInboxHighlight(id, token);
        return;
      }
      _inboxScrollCtrl.jumpTo(next);
      await _waitNextFrame();
    }
  }

  /// 条目不存在/已删除/换号失效：清掉高亮与滚动状态，只给通用提示，不泄露旧原文。
  void _clearMissingInboxHighlight(String id, int token) {
    if (!mounted || token != _highlightToken) return;
    if (_activeHighlightId != id) return;
    _highlightToken++;
    _activeHighlightId = null;
    _inboxRevealActive = false;
    _highlightScrollScheduled = true;
    setState(() {});
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(const SnackBar(content: Text('该条已不存在')));
  }

  /// 条目在数据刷新/删除后消失时及时清理，不让高亮/滚动继续指向它。
  void _checkInboxHighlightStillExists() {
    final id = _activeHighlightId;
    if (id == null || _tab != 3 || !_inboxRevealActive) return;
    if (_inboxHasItem(id)) return;
    final token = _highlightToken;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || token != _highlightToken) return;
      if (_activeHighlightId != id || _inboxHasItem(id)) return;
      _clearMissingInboxHighlight(id, token);
    });
  }

  /// 当前可见筛选：显式筛选优先；否则若高亮目标在收集箱中则自动显示它所在的
  /// 桶（已处理/处理中的条目也能直达），其余回落到“待整理优先”的默认规则。
  InboxOrganizeStatus _resolveInboxFilter(
    AppState s,
    Map<InboxOrganizeStatus, List<Map<String, dynamic>>> buckets,
  ) {
    final chosen = _inboxFilter;
    if (chosen != null) return chosen;
    final id = _activeHighlightId;
    if (id != null) {
      for (final status in InboxOrganizeStatus.values) {
        if (buckets[status]!.any((it) => it['id']?.toString() == id)) {
          return status;
        }
      }
    }
    return defaultInboxOrganizeFilter(s.inbox);
  }

  Widget _withHighlight(String id, Widget child) {
    if (_activeHighlightId == null || _activeHighlightId != id) return child;
    final cs = Theme.of(context).colorScheme;
    return KeyedSubtree(
      key: ValueKey('action-highlight-$id'),
      child: Container(
        key: _highlightAnchorKey,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: cs.primary, width: 2),
          color: cs.primaryContainer.withValues(alpha: 0.35),
        ),
        child: child,
      ),
    );
  }

  /// 列表底部滚动留白：FAB 高度 + 间距 + SafeArea 底部，最后一行不被悬浮按钮遮挡。
  double _listBottomPadding() => actionListBottomPadding(
    safeAreaBottom: MediaQuery.paddingOf(context).bottom,
  );

  /// 待办完成切换：同一条待办在处理中时忽略重复点击。
  Future<void> _toggleTodo(AppState s, Map<String, dynamic> t) async {
    final id = t['id'].toString();
    if (_todoBusy.contains(id)) return;
    setState(() => _todoBusy.add(id));
    try {
      await s.toggleTodo(t);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('更新待办失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _todoBusy.remove(id));
    }
  }

  Future<void> _deleteTransaction(AppState s, Map<String, dynamic> tx) async {
    try {
      await s.deleteItem('transactions', tx['id'].toString());
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('账单已删除')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('删除失败：$e')));
      }
    }
  }

  /// 收集箱操作：同一条目处理中时忽略重复点击。
  Future<void> _runInboxAction(
    String id,
    Future<void> Function() action,
    String okMsg,
  ) async {
    if (_inboxBusy.contains(id)) return;
    setState(() => _inboxBusy.add(id));
    try {
      await action();
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(okMsg)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('操作失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _inboxBusy.remove(id));
    }
  }

  Future<void> _addTodoDialog({String? initial, String? goalId}) async {
    final ctrl = TextEditingController(text: initial);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新增私有待办'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '待办内容'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      await widget.state.addTodo(
        ctrl.text,
        goalId: goalId,
        dueDate: _tab == 0
            ? _todoDate?.toIso8601String().split('T').first
            : null,
      );
    }
  }

  Future<void> _addTransactionDialog({
    double? initialAmount,
    String initialType = 'expense',
    String initialCategory = '餐饮',
    String initialNote = '',
    Map<String, dynamic>? editing,
  }) async {
    final isEdit = editing != null;
    final String myName = (widget.state.currentMember?['name'] ?? '')
        .toString()
        .trim();
    final amountCtrl = TextEditingController(
      text: initialAmount != null && initialAmount > 0
          ? initialAmount.toString()
          : (isEdit ? ((editing['amount'] as num?)?.toString() ?? '') : ''),
    );
    final noteCtrl = TextEditingController(
      text: isEdit ? (editing['note']?.toString() ?? '') : initialNote,
    );
    final String rawType = isEdit
        ? (editing['type']?.toString() ?? initialType)
        : initialType;
    String type = rawType == 'income' ? 'income' : 'expense';
    final String rawCategory = isEdit
        ? (editing['category']?.toString() ?? initialCategory)
        : initialCategory;
    final bool rawCategoryEmpty = isEdit && rawCategory.trim().isEmpty;
    String category = kExpenseCategories.contains(rawCategory)
        ? rawCategory
        : '其他';
    final String dialogInitialCategory = category;
    // 默认只改本笔；勾选「以后同类也这样分」才预览并保存规则。
    bool learnRule = false;
    String occurredDate = isEdit
        ? appFormatYmd(
            parseLedgerTimestamp(editing['occurred_at'])?.toLocal() ??
                DateTime.now(),
          )
        : appFormatYmd(DateTime.now());

    // AA 分摊草稿：第一行固定是「我」（记账人自己的份额），其余是可增删的成员行。
    bool aaEnabled = false;
    final myAmountCtrl = TextEditingController(text: '0');
    final List<_AaDraftRow> aaRows = <_AaDraftRow>[];
    if (isEdit) {
      final split = decodeAaSplit(editing['split_json']);
      if (split != null) {
        aaEnabled = true;
        double myShare = 0;
        for (final entry in split) {
          final name = (entry['name'] ?? '').toString().trim();
          final amount = (entry['amount'] as num).toDouble();
          if (name == '我' || (myName.isNotEmpty && name == myName)) {
            myShare += amount;
          } else {
            aaRows.add(_AaDraftRow(name: name, amount: _plainAmount(amount)));
          }
        }
        myAmountCtrl.text = _plainAmount(myShare);
      }
    }
    String? aaError;

    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) {
          final double total = double.tryParse(amountCtrl.text.trim()) ?? 0;
          double aaSum = 0;
          if (aaEnabled) {
            aaSum += double.tryParse(myAmountCtrl.text.trim()) ?? 0;
            for (final r in aaRows) {
              aaSum += double.tryParse(r.amountCtrl.text.trim()) ?? 0;
            }
          }
          final double aaDiff = total - aaSum;
          final bool aaMismatch = aaEnabled && aaDiff.abs() > 0.005;
          return AlertDialog(
            title: Text(
              isEdit
                  ? '编辑账单'
                  : (initialAmount != null ? 'AI 识图记账确认' : '记一笔（个人私密账本）'),
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'expense', label: Text('支出')),
                      ButtonSegment(value: 'income', label: Text('收入')),
                    ],
                    selected: {type},
                    onSelectionChanged: (v) => setD(() => type = v.first),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: amountCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: const InputDecoration(
                      labelText: '金额（元）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    onChanged: (_) => setD(() {}),
                  ),
                  const SizedBox(height: 10),
                  const Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '选择分类',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: kExpenseCategories
                        .map(
                          (c) => ChoiceChip(
                            label: Text(c),
                            selected: category == c,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setD(() => category = c),
                          ),
                        )
                        .toList(),
                  ),
                  if (category != dialogInitialCategory) ...[
                    const SizedBox(height: 4),
                    CheckboxListTile(
                      key: const ValueKey('ledger-learn-rule'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: learnRule,
                      onChanged: (v) => setD(() => learnRule = v ?? false),
                      title: const Text(
                        '以后同类也这样分',
                        style: TextStyle(fontSize: 12.5),
                      ),
                      subtitle: const Text(
                        '默认只改本笔；勾选后先预览再保存本人规则，规则只补空分类',
                        style: TextStyle(fontSize: 11),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  TextField(
                    controller: noteCtrl,
                    decoration: const InputDecoration(
                      labelText: '备注（商户/说明）',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  AppDatePickerField(
                    key: const ValueKey('ledger-date-field'),
                    label: '日期',
                    value: occurredDate,
                    firstDate: DateTime(2000),
                    clearable: false,
                    onChanged: (v) {
                      if (v != null && v.trim().isNotEmpty) {
                        setD(() => occurredDate = v);
                      }
                    },
                  ),
                  const Divider(height: 22),
                  SwitchListTile(
                    key: const ValueKey('ledger-aa-toggle'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text('AA 分摊'),
                    subtitle: const Text(
                      '填每位成员分摊的金额，用于 AA 结算（仅作建议，不自动转账）',
                      style: TextStyle(fontSize: 11),
                    ),
                    value: aaEnabled,
                    onChanged: (v) => setD(() {
                      aaEnabled = v;
                      aaError = null;
                    }),
                  ),
                  if (aaEnabled) ...[
                    const SizedBox(height: 4),
                    const Row(
                      children: [
                        Expanded(
                          flex: 4,
                          child: Text(
                            '成员',
                            style: TextStyle(fontSize: 12, color: Colors.grey),
                          ),
                        ),
                        SizedBox(width: 8),
                        Expanded(
                          flex: 5,
                          child: Text(
                            '分摊金额（元）',
                            style: TextStyle(fontSize: 12, color: Colors.grey),
                          ),
                        ),
                        SizedBox(width: 32),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        const Expanded(
                          flex: 4,
                          child: Text(
                            '我',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 5,
                          child: TextField(
                            key: const ValueKey('ledger-aa-my-amount'),
                            controller: myAmountCtrl,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                            ),
                            decoration: const InputDecoration(
                              isDense: true,
                              border: OutlineInputBorder(),
                              hintText: '0',
                            ),
                            onChanged: (_) => setD(() {}),
                          ),
                        ),
                        const SizedBox(width: 32),
                      ],
                    ),
                    const SizedBox(height: 6),
                    ...aaRows.map((row) {
                      final int index = aaRows.indexOf(row);
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Row(
                          children: [
                            Expanded(
                              flex: 4,
                              child: KeyedSubtree(
                                key: ValueKey('ledger-aa-name-$index'),
                                child: AppMemberDropdown(
                                  state: widget.state,
                                  value: row.nameCtrl.text.trim().isEmpty
                                      ? null
                                      : row.nameCtrl.text.trim(),
                                  label: '成员',
                                  hint: '选成员',
                                  customLabel: '外部成员…',
                                  onChanged: (v) =>
                                      setD(() => row.nameCtrl.text = v ?? ''),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 5,
                              child: TextField(
                                key: ValueKey('ledger-aa-amount-$index'),
                                controller: row.amountCtrl,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                      decimal: true,
                                    ),
                                decoration: const InputDecoration(
                                  isDense: true,
                                  border: OutlineInputBorder(),
                                  hintText: '0',
                                ),
                                onChanged: (_) => setD(() {}),
                              ),
                            ),
                            SizedBox(
                              width: 32,
                              child: IconButton(
                                key: ValueKey('ledger-aa-remove-$index'),
                                padding: EdgeInsets.zero,
                                icon: const Icon(
                                  Icons.remove_circle_outline,
                                  size: 20,
                                ),
                                tooltip: '删除成员',
                                onPressed: () =>
                                    setD(() => aaRows.removeAt(index)),
                              ),
                            ),
                          ],
                        ),
                      );
                    }),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        key: const ValueKey('ledger-aa-add'),
                        onPressed: () => setD(() => aaRows.add(_AaDraftRow())),
                        icon: const Icon(Icons.add, size: 18),
                        label: const Text('添加成员'),
                      ),
                    ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '分摊合计 ¥${aaSum.toStringAsFixed(2)} / 总额 ¥${total.toStringAsFixed(2)}',
                        key: const ValueKey('ledger-aa-summary'),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (aaMismatch)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            aaDiff > 0
                                ? '还差 ¥${aaDiff.toStringAsFixed(2)}'
                                : '超出 ¥${(-aaDiff).toStringAsFixed(2)}',
                            key: const ValueKey('ledger-aa-diff-warning'),
                            style: const TextStyle(
                              fontSize: 12,
                              color: kWarning,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    if (aaError != null)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            aaError!,
                            key: const ValueKey('ledger-aa-error'),
                            style: const TextStyle(
                              fontSize: 12,
                              color: kDanger,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const ValueKey('ledger-save'),
                onPressed: () {
                  List<Map<String, dynamic>>? splitEntries;
                  if (aaEnabled) {
                    final double t =
                        double.tryParse(amountCtrl.text.trim()) ?? 0;
                    if (!t.isFinite || t <= 0) {
                      setD(() => aaError = '请先填写大于 0 的总金额');
                      return;
                    }
                    final double? mine = double.tryParse(
                      myAmountCtrl.text.trim(),
                    );
                    if (mine == null || !mine.isFinite || mine < 0) {
                      setD(() => aaError = '「我」的分摊金额需为不小于 0 的数字');
                      return;
                    }
                    final List<Map<String, dynamic>> entries =
                        <Map<String, dynamic>>[
                          {
                            'name': '我',
                            'amount': double.parse(mine.toStringAsFixed(2)),
                          },
                        ];
                    double sum = mine;
                    for (int i = 0; i < aaRows.length; i++) {
                      final r = aaRows[i];
                      final String name = r.nameCtrl.text.trim();
                      final double? amt = double.tryParse(
                        r.amountCtrl.text.trim(),
                      );
                      if (name.isEmpty) {
                        setD(() => aaError = '第 ${i + 1} 位成员的姓名不能为空');
                        return;
                      }
                      if (amt == null || !amt.isFinite || amt < 0) {
                        setD(() => aaError = '「$name」的分摊金额需为不小于 0 的数字');
                        return;
                      }
                      sum += amt;
                      entries.add({
                        'name': name,
                        'amount': double.parse(amt.toStringAsFixed(2)),
                      });
                    }
                    if ((t - sum).abs() > 0.005) {
                      final String dir = t - sum > 0 ? '还差' : '超出';
                      setD(
                        () => aaError =
                            '分摊合计与总额不一致：$dir ¥${(t - sum).abs().toStringAsFixed(2)}',
                      );
                      return;
                    }
                    splitEntries = entries;
                  }
                  Navigator.pop(ctx, <String, dynamic>{
                    'type': type,
                    'category': category,
                    'note': noteCtrl.text,
                    'occurred_at': occurredDate,
                    'split_json': splitEntries == null
                        ? null
                        : jsonEncode(splitEntries),
                    'learn_rule':
                        learnRule && category != dialogInitialCategory,
                  });
                },
                child: Text(isEdit ? '保存修改' : '确认入账'),
              ),
            ],
          );
        },
      ),
    );
    final amt = double.tryParse(amountCtrl.text.trim());
    final String note = result?['note']?.toString() ?? noteCtrl.text;
    final String? splitJson = result?['split_json']?.toString();
    if (result == null) return;
    if (amt == null || !amt.isFinite || amt <= 0) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('请输入大于 0 的金额')));
      }
      return;
    }
    final String finalType = result['type']?.toString() ?? type;
    final String finalCategoryRaw = result['category']?.toString() ?? category;
    final bool categoryChanged =
        finalCategoryRaw.trim() != dialogInitialCategory.trim();
    // 低置信度待核对交易分类为空时，未改分类不强行写成「其他」，保留空分类让规则/历史补全
    final String finalCategory =
        (isEdit && !categoryChanged && rawCategoryEmpty)
        ? ''
        : finalCategoryRaw;
    final bool learnRuleNow =
        result['learn_rule'] == true &&
        categoryChanged &&
        finalCategoryRaw.trim().isNotEmpty;
    final String finalOccurred =
        (result['occurred_at']?.toString().trim() ?? '').isNotEmpty
        ? result['occurred_at'].toString().trim()
        : occurredDate;
    try {
      if (isEdit) {
        // 更新是「最小键合并」：带上完整字段与 id，split_json 即使为 null 也要显式传入才能清空旧分摊。
        await widget.state.saveTransaction(<String, dynamic>{
          ...editing,
          'amount': amt,
          'type': finalType,
          'category': finalCategory,
          'note': note,
          'occurred_at': finalOccurred,
          'split_json': splitJson,
          if (categoryChanged) 'category_source': 'user',
        });
      } else {
        await widget.state.saveTransaction(<String, dynamic>{
          'amount': amt,
          'type': finalType,
          'category': finalCategory,
          'note': note,
          'occurred_at': finalOccurred,
          'source': 'manual',
          'confirm_status': 'confirmed',
          'split_json': ?splitJson,
        });
      }
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(isEdit ? '账单已更新' : '已入账')));
        if (learnRuleNow) {
          // 另选「以后同类也这样分」：先预览命中范围，确认后才保存本人规则。
          await previewAndSaveTxnRule(
            context,
            state: widget.state,
            txnId: isEdit ? editing['id']?.toString() : null,
            counterparty: isEdit ? editing['counterparty']?.toString() : null,
            merchant: isEdit ? editing['merchant']?.toString() : null,
            note: note,
            category: finalCategoryRaw.trim(),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存失败：$e')));
      }
    }
  }

  /// 导入账单：原生选文件（≤2MB，UTF-8/GBK 自动识别）→ 后端解析 CSV → 展示导入结果。
  Future<void> _importTransactionsCsv() async {
    if (_importing) return;
    Map<String, String>? picked;
    try {
      picked = await NativeBridge.pickTextFile();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导入失败：$e')));
      }
      return;
    }
    if (picked == null) return;
    if (!mounted) return;
    final content = picked['content'] ?? '';
    final fileName = picked['name'] ?? '账单文件';
    setState(() => _importing = true);
    try {
      final result = await widget.state.importTransactionsCsv(content);
      if (!mounted) return;
      await _showImportResult(result, fileName);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导入失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _showImportResult(
    Map<String, dynamic> result,
    String fileName,
  ) async {
    final imported = (result['imported'] as num?)?.toInt() ?? 0;
    final skipped = (result['skipped'] as num?)?.toInt() ?? 0;
    final rawErrors = result['errors'];
    final List<dynamic> errors = rawErrors is List
        ? rawErrors
        : const <dynamic>[];
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final shown = errors.take(5).toList();
        final rest = errors.length - shown.length;
        return AlertDialog(
          title: const Text('导入完成'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  fileName,
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
                const SizedBox(height: 6),
                Text(
                  '导入 $imported 条 · 跳过 $skipped 条',
                  key: const ValueKey('import-result-summary'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (shown.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  const Text(
                    '以下行未导入：',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  const SizedBox(height: 4),
                  ...shown.map((e) {
                    final Map<dynamic, dynamic> m = e is Map
                        ? e
                        : const <dynamic, dynamic>{};
                    final row = m['row']?.toString() ?? '?';
                    final message = m['message']?.toString() ?? '格式不正确';
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text(
                        '第 $row 行：$message',
                        style: const TextStyle(fontSize: 12),
                      ),
                    );
                  }),
                  if (rest > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '另有 $rest 条错误未显示',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.grey,
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('知道了'),
            ),
          ],
        );
      },
    );
  }

  Widget _monthStat(String label, double value, Color color, Key key) {
    final prefix = value < 0 ? '-' : '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontSize: 11, color: Colors.grey)),
        const SizedBox(height: 2),
        Text(
          _hideTotals ? '••••' : '$prefix¥${formatMoney(value.abs())}',
          key: key,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: color,
          ),
        ),
      ],
    );
  }

  /// 本月总览：只按 occurred_at 的本地月份归属，收入/支出看 type（沿用 _isPositiveTx，refund 计收入侧）。
  Widget _buildMonthOverview(
    String monthKey,
    double income,
    double expense,
    double balance,
  ) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: const ValueKey('ledger-month-overview'),
      margin: const EdgeInsets.only(bottom: 4),
      color: cs.primaryContainer,
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$monthKey 本月总览',
              style: Theme.of(context).textTheme.labelMedium
                  ?.copyWith(color: cs.onPrimaryContainer),
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: _monthStat(
                    '本月收入',
                    income,
                    const Color(0xFF10B981),
                    const ValueKey('ledger-month-income'),
                  ),
                ),
                Expanded(
                  child: _monthStat(
                    '本月支出',
                    expense,
                    const Color(0xFFE11D48),
                    const ValueKey('ledger-month-expense'),
                  ),
                ),
                Expanded(
                  child: _monthStat(
                    '本月结余',
                    balance,
                    cs.primary,
                    const ValueKey('ledger-month-balance'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLedgerFilterBar(List<Map<String, dynamic>> confirmed) {
    final expenseCount = confirmed.where((tx) => !_isPositiveTx(tx)).length;
    final incomeCount = confirmed.where(_isPositiveTx).length;
    final filters = <(String, String, int)>[
      ('all', '全部', confirmed.length),
      ('expense', '支出', expenseCount),
      ('income', '收入', incomeCount),
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final f in filters) ...[
                  ChoiceChip(
                    key: ValueKey('ledger-filter-${f.$1}'),
                    label: Text('${f.$2} ${f.$3}'),
                    selected: _ledgerFilter == f.$1,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => setState(() => _ledgerFilter = f.$1),
                  ),
                  const SizedBox(width: 6),
                ],
              ],
            ),
          ),
          const SizedBox(height: 6),
          TextField(
            key: const ValueKey('ledger-search-field'),
            controller: _ledgerSearchCtrl,
            onChanged: (v) => setState(() => _ledgerQuery = v),
            textInputAction: TextInputAction.search,
            style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(
              hintText: '搜索备注 / 分类 / 金额',
              hintStyle: const TextStyle(fontSize: 13),
              prefixIcon: const Icon(Icons.search, size: 18),
              prefixIconConstraints: const BoxConstraints(
                minWidth: 36,
                minHeight: 36,
              ),
              suffixIcon: _ledgerQuery.isEmpty
                  ? null
                  : IconButton(
                      key: const ValueKey('ledger-search-clear'),
                      tooltip: '清空搜索',
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () {
                        _ledgerSearchCtrl.clear();
                        setState(() => _ledgerQuery = '');
                      },
                    ),
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 8,
                vertical: 8,
              ),
              border: const OutlineInputBorder(),
            ),
          ),
        ],
      ),
    );
  }

  /// v2.2 P1：记账常驻区 —— 记一笔 / 待核对 / 工具；低频操作收进「工具」面板。
  Widget _buildLedgerShortcuts(AppState s) {
    // v2.3 B1：统一数据源计数（本机通知 + 待确认流水 + 入站事件，按明确关联去重）。
    final pendingTotal = s.pendingReviewCount;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          Expanded(
            child: FilledButton.tonalIcon(
              key: const ValueKey('ledger-quick-add'),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                visualDensity: VisualDensity.compact,
              ),
              onPressed: s.isConfigured ? () => _addTransactionDialog() : null,
              icon: const Icon(Icons.edit_note, size: 17),
              label: const Text('记一笔', style: TextStyle(fontSize: 12)),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: OutlinedButton.icon(
              key: const ValueKey('ledger-reconcile-entry'),
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                visualDensity: VisualDensity.compact,
              ),
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => ReconcilePage(state: s),
                ),
              ),
              icon: const Icon(Icons.fact_check_outlined, size: 17),
              label: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  pendingTotal > 0 ? '待核对 $pendingTotal' : '待核对',
                  maxLines: 1,
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          IconButton.filledTonal(
            tooltip: '资金日历',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => CashCalendarPage(state: s),
              ),
            ),
            icon: const Icon(Icons.calendar_month_outlined, size: 19),
          ),
          Expanded(
            child: OutlinedButton.icon(
              key: const ValueKey('ledger-tools-button'),
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                visualDensity: VisualDensity.compact,
              ),
              onPressed: () => _showLedgerToolsSheet(s),
              icon: const Icon(Icons.apps_outlined, size: 17),
              label: const Text('工具', style: TextStyle(fontSize: 12)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDuplicateBanner(List<List<Map<String, dynamic>>> groups) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      color: kWarning.withValues(alpha: 0.12),
      child: ListTile(
        key: const ValueKey('ledger-duplicate-banner'),
        leading: const Icon(Icons.warning_amber_rounded, color: kWarning),
        title: Text(
          '发现 ${groups.length} 组疑似重复',
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
        ),
        subtitle: const Text(
          '金额、方向、成员相同且时间相差不超过 5 分钟，点开逐组确认',
          style: TextStyle(fontSize: 12),
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => _showDuplicateSheet(groups),
      ),
    );
  }

  Future<void> _showDuplicateSheet(
    List<List<Map<String, dynamic>>> groups,
  ) async {
    final remaining = List<List<Map<String, dynamic>>>.of(groups);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheet) => SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(sheetCtx).size.height * 0.82,
            ),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '疑似重复的账目',
                    style: Theme.of(sheetCtx).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    '金额、方向、成员相同，且时间相差不超过 5 分钟；合并时保留最早的一条。',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  const SizedBox(height: 8),
                  if (remaining.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Center(child: Text('已处理完所有疑似重复')),
                    ),
                  ...remaining.map(
                    (group) => _duplicateGroupCard(group, remaining, setSheet),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _duplicateGroupCard(
    List<Map<String, dynamic>> group,
    List<List<Map<String, dynamic>>> remaining,
    StateSetter setSheet,
  ) {
    final key = _duplicateGroupKey(group);
    return AppCard(
      key: ValueKey('duplicate-group-$key'),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ...group.map((tx) {
            final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
            final isPositive = _isPositiveTx(tx);
            final cat = _isRefundTx(tx)
                ? '退款'
                : (tx['category'] ?? '其他').toString();
            final note = (tx['note'] ?? '').toString();
            final occurred = parseLedgerTimestamp(tx['occurred_at']);
            final timeLabel = occurred == null
                ? (tx['occurred_at'] ?? '').toString()
                : _formatLocalDateTime(occurred.toLocal());
            final sourceLabel = _ledgerSourceLabel(tx['source']?.toString());
            return Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          note.isNotEmpty ? note : cat,
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 14,
                          ),
                        ),
                        Text(
                          '$cat · $timeLabel',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.grey,
                          ),
                        ),
                        Text(
                          '来源：$sourceLabel',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.grey,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${isPositive ? '+' : '-'}¥${amt.toStringAsFixed(2)}',
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                      color: isPositive
                          ? const Color(0xFF10B981)
                          : const Color(0xFFE11D48),
                    ),
                  ),
                ],
              ),
            );
          }),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  key: ValueKey('duplicate-keep-$key'),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () {
                    final ownerId =
                        widget.state.currentMember?['id']?.toString() ?? '';
                    final fps = duplicateGroupFingerprints(
                      group,
                      fallbackOwnerId: ownerId,
                    );
                    unawaited(widget.state.ignoreDuplicateFingerprints(fps));
                    setState(() {});
                    setSheet(() => remaining.remove(group));
                  },
                  child: const Text('保留两条', style: TextStyle(fontSize: 12)),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                child: FilledButton(
                  key: ValueKey('duplicate-merge-$key'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () =>
                      _mergeDuplicateGroup(group, remaining, setSheet),
                  child: const Text(
                    '合并为一条（保留最早）',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 组内已按时间升序 → 保留第一条，删除其余；group 从底部弹层的待处理列表移除。
  Future<void> _mergeDuplicateGroup(
    List<Map<String, dynamic>> group,
    List<List<Map<String, dynamic>>> remaining,
    StateSetter setSheet,
  ) async {
    try {
      for (final tx in group.skip(1)) {
        final id = tx['id']?.toString() ?? '';
        if (id.isEmpty) continue;
        await widget.state.deleteItem('transactions', id);
      }
      remaining.remove(group);
      setSheet(() {});
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已合并 ${group.length} 条为 1 条，保留最早一条')),
        );
      }
    } catch (e) {
      if (mounted) {
        setSheet(() {});
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('合并失败：$e')));
      }
    }
  }

  /// 拍照或选支付截图 → 本地压缩(~100KB) → 日日新 6.9 Flash 多模态识图提取记账字段
  Future<void> _recognizeFromImage(ImageSource source) async {
    final file = await _picker.pickImage(
      source: source,
      maxWidth: 1024,
      maxHeight: 1024,
      imageQuality: 72,
    );
    if (file == null) return;
    setState(() => _recognizing = true);
    try {
      final bytes = await file.readAsBytes();
      // 先在本机 OCR 判定内容；失败/无法判定/命中敏感内容都不上传云端。
      final precheck = await precheckClientImageForCloud(
        _preprocess,
        bytes,
        name: file.name,
        mimeType: 'image/jpeg',
        filePath: file.path,
      );
      if (!mounted) return;
      if (!precheck.allowed) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '${precheck.reason ?? '图片未通过本机安全预检，不会上传云端模型。'}也可直接手动记一笔。',
            ),
          ),
        );
        return;
      }
      final upload = precheck.preprocess!;
      final b64 = base64Encode(upload.bytes);
      final res = await widget.state.client.recognizeTransactionImage(
        b64,
        mime: upload.mimeType,
      );
      if (!mounted) return;
      await _addTransactionDialog(
        initialAmount: (res['amount'] as num?)?.toDouble(),
        initialType: res['type']?.toString() ?? 'expense',
        initialCategory: res['category']?.toString() ?? '其他',
        initialNote: res['note']?.toString() ?? '',
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('AI 识图记账失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _recognizing = false);
    }
  }

  Future<void> _addGoalDialog({String? preset}) async {
    final draft = switch (preset) {
      'milestone' => ('完成 10 件事', '10', '件'),
      'finance' => ('个人结余', '1000', '元'),
      'sleep' => ('睡够 7 小时', '20', '天'),
      'screen' => ('每日屏幕不超 4 小时', '15', '天'),
      _ => ('', '10', '次'),
    };
    final titleCtrl = TextEditingController(text: draft.$1);
    final targetCtrl = TextEditingController(text: draft.$2);
    final unitCtrl = TextEditingController(text: draft.$3);
    String type = preset ?? 'milestone';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('新增个人目标'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: titleCtrl,
                  decoration: const InputDecoration(
                    labelText: '目标名称',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                const Text(
                  '目标类型',
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children:
                      const [
                            ('milestone', '里程碑'),
                            ('finance', '个人财务'),
                            ('sleep', '睡眠达标'),
                            ('screen', '屏幕控制'),
                          ]
                          .map(
                            (pair) => ChoiceChip(
                              label: Text(pair.$2),
                              selected: type == pair.$1,
                              visualDensity: VisualDensity.compact,
                              onSelected: (_) => setD(() {
                                type = pair.$1;
                                unitCtrl.text = switch (type) {
                                  'finance' => '元',
                                  'milestone' => '件',
                                  _ => '天',
                                };
                              }),
                            ),
                          )
                          .toList(),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: targetCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '目标数值',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: unitCtrl,
                  decoration: const InputDecoration(
                    labelText: '单位（如 元/本/天）',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (ok == true && titleCtrl.text.trim().isNotEmpty) {
      await widget.state.addGoal(
        title: titleCtrl.text,
        goalType: type,
        targetValue: double.tryParse(targetCtrl.text) ?? 1,
        unit: unitCtrl.text,
      );
    }
  }

  Future<void> _addInboxDialog() async {
    final ctrl = TextEditingController();
    final urlCtrl = TextEditingController();
    String? uploadedImageUrl;
    bool uploading = false;

    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            4,
            18,
            MediaQuery.of(ctx).viewInsets.bottom + 18,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '记入收集箱（支持文字 / 链接 / 图片）',
                  style: Theme.of(ctx).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 12),
                VoiceAssistTextField(
                  controller: ctrl,
                  voiceService: widget.voiceService,
                  fieldKey: const ValueKey('inbox-quick-input'),
                  voiceButtonKey: const ValueKey('inbox-quick-voice'),
                  undoButtonKey: const ValueKey('inbox-quick-voice-undo'),
                  statusKey: const ValueKey('inbox-quick-voice-status'),
                  autofocus: true,
                  minLines: 2,
                  maxLines: 4,
                  labelText: '灵感、备忘或待整理内容',
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: urlCtrl,
                  decoration: const InputDecoration(
                    labelText: '网页链接（选填，https://...）',
                    prefixIcon: Icon(Icons.link, size: 18),
                  ),
                ),
                const SizedBox(height: 12),
                // 窄屏/大字体下按钮可换行，避免「添加图片 / 拍照 / 存入」挤出屏幕。
                OverflowBar(
                  alignment: MainAxisAlignment.end,
                  spacing: 8,
                  overflowSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: uploading
                          ? null
                          : () async {
                              final f = await _picker.pickImage(
                                source: ImageSource.gallery,
                                maxWidth: 1280,
                                maxHeight: 1280,
                                imageQuality: 75,
                              );
                              if (f == null) return;
                              setS(() => uploading = true);
                              try {
                                final bytes = await f.readAsBytes();
                                final res = await widget.state.client
                                    .uploadImage(base64Encode(bytes));
                                setS(
                                  () =>
                                      uploadedImageUrl = res['url']?.toString(),
                                );
                              } catch (e) {
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('上传图片失败：$e')),
                                  );
                                }
                              } finally {
                                setS(() => uploading = false);
                              }
                            },
                      icon: uploading
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.image_outlined, size: 18),
                      label: Text(uploadedImageUrl != null ? '已附图片 ✓' : '添加图片'),
                    ),
                    OutlinedButton.icon(
                      onPressed: uploading
                          ? null
                          : () async {
                              final f = await _picker.pickImage(
                                source: ImageSource.camera,
                                maxWidth: 1280,
                                maxHeight: 1280,
                                imageQuality: 75,
                              );
                              if (f == null) return;
                              setS(() => uploading = true);
                              try {
                                final bytes = await f.readAsBytes();
                                final res = await widget.state.client
                                    .uploadImage(base64Encode(bytes));
                                setS(
                                  () =>
                                      uploadedImageUrl = res['url']?.toString(),
                                );
                              } catch (e) {
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('上传图片失败：$e')),
                                  );
                                }
                              } finally {
                                setS(() => uploading = false);
                              }
                            },
                      icon: const Icon(Icons.camera_alt_outlined, size: 18),
                      label: const Text('拍照'),
                    ),
                    FilledButton(
                      onPressed: uploading
                          ? null
                          : () => Navigator.pop(ctx, true),
                      child: const Text('存入'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (ok == true &&
        (ctrl.text.trim().isNotEmpty ||
            urlCtrl.text.trim().isNotEmpty ||
            uploadedImageUrl != null)) {
      await widget.state.addInbox(
        ctrl.text,
        imageUrl: uploadedImageUrl,
        url: urlCtrl.text.trim().isEmpty ? null : urlCtrl.text.trim(),
      );
    }
  }

  Future<void> _showQuickAddSheet(BuildContext context) async {
    final cs = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('快捷新增', style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 12),
              GridView.count(
                crossAxisCount: 2,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 2.5,
                children: [
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.checklist,
                    '新增待办',
                    () => _addTodoDialog(),
                    key: const ValueKey('quick-add-todo'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.edit_note,
                    '手动记一笔',
                    () => _addTransactionDialog(),
                    key: const ValueKey('quick-add-transaction'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.camera_alt_outlined,
                    '拍照 AI 记账',
                    () => _recognizeFromImage(ImageSource.camera),
                    key: const ValueKey('quick-add-camera'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.photo_library_outlined,
                    '截图 AI 记账',
                    () => _recognizeFromImage(ImageSource.gallery),
                    key: const ValueKey('quick-add-gallery'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.flag_outlined,
                    '新增个人目标',
                    () => _addGoalDialog(),
                    key: const ValueKey('quick-add-goal'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.inbox_outlined,
                    '记入收集箱',
                    () => _addInboxDialog(),
                    key: const ValueKey('quick-add-inbox'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sheetAction(
    BuildContext ctx,
    ColorScheme cs,
    IconData icon,
    String label,
    VoidCallback onTap, {
    Key? key,
    String? subtitle,
  }) {
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(14),
      onTap: () {
        Navigator.pop(ctx);
        onTap();
      },
      child: Ink(
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(14),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(icon, color: cs.primary, size: 22),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 13.5,
                    ),
                  ),
                  if (subtitle != null)
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// v2.2 P1：各页加号绑定本页主操作（待办/记账/目标/收集箱），长按弹出其他快捷新增方式。
  VoidCallback _fabPrimaryAction() => switch (_tab) {
    0 => _addTodoDialog,
    1 => () => _addTransactionDialog(),
    2 => _addGoalDialog,
    _ => _addInboxDialog,
  };

  String _fabPrimaryLabel() => switch (_tab) {
    0 => '新增待办',
    1 => '记一笔',
    2 => '新增目标',
    _ => '记入收集箱',
  };

  /// v2.2 P1：低频记账操作收进「工具」面板，常驻区只保留记一笔 / 待核对 / 工具。
  Future<void> _showLedgerToolsSheet(AppState s) async {
    final cs = Theme.of(context).colorScheme;
    final nav = Navigator.of(context);
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('记账工具', style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 12),
              GridView.count(
                crossAxisCount: 2,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 2.5,
                children: [
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.file_upload_outlined,
                    '导入账单',
                    () => nav.push(
                      MaterialPageRoute<void>(
                        builder: (_) => BillImportPage(state: s),
                      ),
                    ),
                    key: const ValueKey('ledger-import'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.event_repeat,
                    '周期账',
                    () => nav.push(
                      MaterialPageRoute<void>(
                        builder: (_) => RecurringPage(state: s),
                      ),
                    ),
                    key: const ValueKey('ledger-recurring'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.group_outlined,
                    'AA 结算',
                    () => nav.push(
                      MaterialPageRoute<void>(
                        builder: (_) => AaSettlementPage(state: s),
                      ),
                    ),
                    key: const ValueKey('ledger-aa'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.inbox_outlined,
                    '支付收件箱',
                    () => nav.push(
                      MaterialPageRoute<void>(
                        builder: (_) => const PaymentInboxPage(),
                      ),
                    ),
                    key: const ValueKey('ledger-payment-inbox-entry'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.calendar_view_week_outlined,
                    '预算周期',
                    () => nav.push(
                      MaterialPageRoute<void>(
                        builder: (_) => BudgetPeriodPage(state: s),
                      ),
                    ),
                    key: const ValueKey('ledger-budget-period'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.explore_outlined,
                    '生活规划',
                    () => nav.push(
                      MaterialPageRoute<void>(
                        builder: (_) => LifePlannerPage(state: s),
                      ),
                    ),
                    key: const ValueKey('ledger-life-planner'),
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.receipt_long_outlined,
                    '报销 / 垫付',
                    () => nav.push(
                      MaterialPageRoute<void>(
                        builder: (_) => ReimbursementsPage(state: s),
                      ),
                    ),
                    key: const ValueKey('reimburse_entry'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    if (widget.highlightId != null) _scheduleHighlightReveal();
    return Scaffold(
      appBar: AppBar(
        leading: widget.onOpenDrawer != null
            ? IconButton(
                icon: const Icon(Icons.menu),
                onPressed: widget.onOpenDrawer,
              )
            : null,
        title: const Text('行动与私人记账'),
        actions: [
          // 1.5.0：outbox 待同步胶囊（为 0 时不占空间）；点开查看队列并重试失败项。
          _OutboxBadge(state: s),
          if (_tab == 1 && s.isConfigured) ...[
            IconButton(
              tooltip: 'AI 识图记账（相册/小票）',
              icon: _recognizing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.document_scanner_outlined),
              onPressed: _recognizing
                  ? null
                  : () => _recognizeFromImage(ImageSource.gallery),
            ),
            IconButton(
              tooltip: '拉取本机支付通知',
              icon: const Icon(Icons.notifications_active_outlined),
              onPressed: () async {
                final count = await s.syncPendingPaymentNotifications();
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        count < 0
                            ? '部分通知导入失败，已保留，请重试'
                            : count > 0
                            ? '已导入 $count 条待确认自动记账'
                            : '暂无新的支付通知',
                      ),
                    ),
                  );
                }
              },
            ),
          ],
        ],
      ),
      // v1.9 O1：待办为空时只保留空态大按钮，隐藏 FAB，避免两个主按钮重复。
      // v2.4 R4：记账页常驻区已提供「记一笔」主按钮，隐藏重复的浮动按钮。
      // v2.2 P1：其余分页 FAB 点击绑定当前分页主操作，长按弹出其他快捷新增方式。
      floatingActionButton:
          s.isConfigured && _tab != 1 && !(_tab == 0 && s.todos.isEmpty)
          ? Semantics(
              button: true,
              label: '${_fabPrimaryLabel()}（长按更多新增方式）',
              child: GestureDetector(
                key: const ValueKey('action-fab'),
                onLongPress: () => _showQuickAddSheet(context),
                child: FloatingActionButton(
                  onPressed: _fabPrimaryAction(),
                  child: const Icon(Icons.add),
                ),
              ),
            )
          : null,
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: SegmentedButton<int>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 0, label: Text('待办')),
                ButtonSegment(value: 1, label: Text('记账')),
                ButtonSegment(value: 2, label: Text('目标')),
                ButtonSegment(value: 3, label: Text('收集箱')),
              ],
              selected: {_tab},
              onSelectionChanged: (v) => setState(() {
                _tab = v.first;
                if (_tab == 1) {
                  unawaited(_refreshServerLedgerSummary());
                }
              }),
            ),
          ),
          if (_tab == 1) _buildLedgerTwoRowHeader(s),
          Expanded(
            child: RefreshIndicator(
              onRefresh: s.syncAll,
              child: _tab == 0
                  ? _buildTodos(s)
                  : _tab == 1
                  ? _buildLedger(s)
                  : _tab == 2
                  ? _buildGoals(s)
                  : _buildInbox(s),
            ),
          ),
        ],
      ),
    );
  }

  (IconData, Color) _categoryStyle(String cat, bool isIncome) {
    if (isIncome) return (Icons.savings_outlined, const Color(0xFF10B981));
    switch (cat) {
      case '餐饮':
        return (Icons.restaurant_outlined, const Color(0xFFF97316));
      case '交通':
        return (Icons.directions_subway_outlined, const Color(0xFF3B82F6));
      case '购物':
        return (Icons.shopping_bag_outlined, const Color(0xFFEC4899));
      case '日用':
        return (Icons.local_mall_outlined, const Color(0xFF8B5CF6));
      case '娱乐':
        return (Icons.sports_esports_outlined, const Color(0xFF6366F1));
      case '学习':
        return (Icons.menu_book_outlined, const Color(0xFF0EA5E9));
      case '订阅':
        return (Icons.autorenew, const Color(0xFF14B8A6));
      case '医疗':
        return (Icons.local_hospital_outlined, const Color(0xFFEF4444));
      default:
        return (Icons.receipt_long_outlined, const Color(0xFF64748B));
    }
  }

  Widget _todoFilterBar(AppState s, int openCount, int doneCount) {
    final filters = <(String, String, int)>[
      ('all', '全部', openCount + doneCount),
      ('open', '未完成', openCount),
      ('done', '已完成', doneCount),
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                for (int i = 0; i < filters.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  Flexible(
                    child: ChoiceChip(
                      key: ValueKey('todo-filter-${filters[i].$1}'),
                      label: Text(
                        '${filters[i].$2} ${filters[i].$3}',
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                      ),
                      selected: _todoFilter == filters[i].$1,
                      showCheckmark: false,
                      visualDensity: const VisualDensity(
                        horizontal: -3,
                        vertical: -3,
                      ),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      labelPadding: const EdgeInsets.symmetric(horizontal: 2),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      onSelected: (_) =>
                          setState(() => _todoFilter = filters[i].$1),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            key: const ValueKey('todo-quick-tools'),
            tooltip: '快捷工具',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
            icon: const Icon(Icons.apps_rounded, size: 22),
            onPressed: () => _showQuickToolsSheet(context),
          ),
        ],
      ),
    );
  }

  /// 待办页顶部「快捷工具」：整齐宫格菜单，替代原先横向截断的 6 个 ActionChip。
  Future<void> _showQuickToolsSheet(BuildContext context) async {
    final s = widget.state;
    final cs = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('快捷工具', style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 12),
              GridView.count(
                crossAxisCount: 2,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 2.7,
                children: [
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.trending_down_rounded,
                    '心愿与追价',
                    () => _pushFromSheet(ctx, const WishlistPage()),
                    key: const ValueKey('wishlist_entry'),
                    subtitle: '${s.wishlist.length} 件心愿',
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.local_shipping_outlined,
                    '快递包裹',
                    () => _pushFromSheet(
                      ctx,
                      PersonalExtrasPage(state: s, initialTab: 2),
                    ),
                    key: const ValueKey('todo-quick-packages'),
                    subtitle: '${s.packages.length} 个在途',
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.handshake_outlined,
                    '家庭交接',
                    () => _pushFromSheet(ctx, HandoffsPage(state: s)),
                    key: const ValueKey('todo-handoffs-entry'),
                    subtitle: '邀请家人接手',
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.school_outlined,
                    '成绩 GPA',
                    () => _pushFromSheet(
                      ctx,
                      PersonalExtrasPage(state: s, initialTab: 1),
                    ),
                    key: const ValueKey('todo-quick-grades'),
                    subtitle: '${s.grades.length} 条成绩',
                  ),
                  _sheetAction(
                    ctx,
                    cs,
                    Icons.medication_outlined,
                    '用药打卡',
                    () => _pushFromSheet(
                      ctx,
                      FamilyHubPage(state: s, initialTab: 3),
                    ),
                    key: const ValueKey('todo-quick-meds'),
                    subtitle: '${s.medications.length} 种用药',
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _pushFromSheet(BuildContext sheetCtx, Widget page) {
    Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page));
  }

  Widget _buildTodos(AppState s) {
    final now = DateTime.now();
    final list = _todoDate == null
        ? s.todos
        : s.todos
              .where(
                (t) => DateUtils.isSameDay(
                  _todoDate,
                  DateTime.tryParse('${t['due_date']}')?.toLocal(),
                ),
              )
              .toList();
    final groups = groupTodos(list, now);
    final openCount =
        groups.pinned.length +
        groups.overdue.length +
        groups.today.length +
        groups.later.length;
    final doneCount = groups.completed.length;
    final sections = <(String, IconData, Color, List<Map<String, dynamic>>)>[
      ('已置顶', Icons.push_pin_outlined, const Color(0xFF2563EB), groups.pinned),
      ('逾期', Icons.error_outline, const Color(0xFFDC2626), groups.overdue),
      ('今天', Icons.today_outlined, const Color(0xFFD97706), groups.today),
      ('以后', Icons.event_outlined, Colors.grey, groups.later),
    ];
    final showOpen = _todoFilter != 'done';
    final showDone = _todoFilter != 'open' && doneCount > 0;
    // 「已完成」在“全部”下默认折叠，“已完成”筛选下直接展开；用户可点标题切换。
    final completedExpanded = _todoFilter == 'done' || _showCompleted;
    // v2.3 B1：统一待核对任务作为「一件待办任务」置顶展示（不进 todos，不可勾选/共享）。
    // 仅在「全部 / 未完成」下展示；「已完成」筛选只关心已完成事项。
    final reviewBoard = s.reconcileBoard;
    final showReviewTask =
        reviewBoard.count > 0 && showOpen && _todoDate == null;
    final pickup = showOpen && _todoDate == null && pickupCount(s) > 0;

    return ListView(
      key: const Key('todo-list'),
      padding: EdgeInsets.fromLTRB(12, 4, 12, _listBottomPadding()),
      children: [
        // v1.8.1：顶部只留清爽的 1 行状态筛选 + 右侧紧凑「快捷工具」菜单；
        // 心愿单与价格追踪已合并为统一入口「心愿与追价」（WishlistPage）。
        _week(now, s.todos),
        if (_todoDate != null)
          TextButton(
            onPressed: () => setState(() => _todoDate = null),
            child: Text('显示全部日期 · 当天 ${list.length} 项'),
          ),
        _todoFilterBar(s, openCount, doneCount),
        if (_todoFilter == 'all' && widget.highlightId == null)
          DayLinks(
            s,
            _todoDate ?? now,
            todoDone: doneCount,
            todoOpen: openCount,
            openInbox: () => setState(() => _tab = 3),
          ),
        if (pickup) ...[
          const SizedBox(height: 6),
          AttentionStrip(s, review: false),
        ],
        if (showReviewTask) _pendingReviewTodoCard(s),
        if (s.todos.isEmpty && !showReviewTask && !pickup && _todoDate == null)
          // v1.9 O1：唯一空态（图标 + 文案 + 主按钮）；此时 FAB 已隐藏，只有一个主入口。
          Padding(
            padding: const EdgeInsets.only(top: 48),
            child: Center(
              child: Column(
                children: [
                  Icon(
                    Icons.checklist_outlined,
                    size: 48,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    '还没有待办，先记下第一件要做的事',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.grey),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(
                    key: const ValueKey('todo-empty-add'),
                    onPressed: _addTodoDialog,
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('新增待办'),
                  ),
                ],
              ),
            ),
          )
        else if (s.todos.isEmpty) ...[
          // 仅剩「核对账单」任务卡时隐藏普通空态，仍保留新增待办按钮。
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Center(
              child: TextButton.icon(
                key: const ValueKey('todo-empty-add'),
                onPressed: _addTodoDialog,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('新增待办'),
              ),
            ),
          ),
        ] else ...[
          // v1.9 O1：空态提示与「已完成」分区互斥显示——
          // 「全部」下未完成清空时直接展示已完成的折叠分区（FAB 仍是唯一新增入口）；
          // 仅「未完成」筛选下无内容时才显示纯文案提示，不再放第二个「新增待办」大按钮。
          if (_todoFilter == 'open' &&
              openCount == 0 &&
              !pickup &&
              !showReviewTask)
            _todoEmptyHint(
              key: const ValueKey('todo-all-done'),
              icon: Icons.task_alt,
              text: '没有未完成的待办',
            ),
          if (_todoFilter == 'done' && doneCount == 0)
            _todoEmptyHint(
              key: const ValueKey('todo-no-done'),
              icon: Icons.check_circle_outline,
              text: '还没有已完成的待办',
            ),
          for (final section in sections)
            if (showOpen && section.$4.isNotEmpty) ...[
              _todoSectionHeader(
                section.$1,
                section.$2,
                section.$3,
                section.$4.length,
              ),
              ...section.$4.map((t) => _todoCard(s, t, false, now: now)),
            ],
          if (showDone) ...[
            _todoSectionHeader(
              '已完成',
              Icons.check_circle_outline,
              Colors.grey,
              doneCount,
              key: const ValueKey('todo-completed-toggle'),
              trailing: Icon(
                completedExpanded ? Icons.expand_less : Icons.expand_more,
                size: 20,
                color: Colors.grey,
              ),
              onTap: _todoFilter == 'done'
                  ? null
                  : () => setState(() => _showCompleted = !_showCompleted),
            ),
            if (completedExpanded)
              ...groups.completed.map((t) => _todoCard(s, t, true, now: now)),
          ],
        ],
      ],
    );
  }

  /// v2.3：待办页顶部的「核对账单」私有任务卡（按一件任务计）。
  /// 数据来自 AppState.reconcileBoard（本机通知优先 + 待确认流水 + 入站事件，按明确关联去重），
  /// 不写入普通 todos，不可勾选/共享/生成家庭任务；点开进入统一的核对页逐条处理。
  Widget _pendingReviewTodoCard(AppState s) {
    final board = s.reconcileBoard;
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        key: const ValueKey('todo-reconcile-card'),
        color: cs.secondaryContainer,
        borderRadius: BorderRadius.circular(kRadiusCard),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('todo-reconcile-open'),
          onTap: () async {
            await Navigator.push<void>(
              context,
              MaterialPageRoute<void>(builder: (_) => ReconcilePage(state: s)),
            );
            if (!mounted) return;
            // 返回后刷新统一列表与账单流水（确认/忽略都可能改变本机通知与待确认流水）。
            unawaited(s.syncPendingPaymentReviews());
            unawaited(s.refreshReconcileLight());
            unawaited(s.syncAll());
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
            child: Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: cs.onSecondaryContainer.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    Icons.fact_check_outlined,
                    size: 20,
                    color: cs.onSecondaryContainer,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '核对账单 · ${board.count} 笔',
                        key: const ValueKey('todo-reconcile-title'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: cs.onSecondaryContainer,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '本机通知 ${board.localCount} · 待确认流水 ${board.flowCount}',
                        key: const ValueKey('todo-reconcile-subtitle'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSecondaryContainer.withValues(alpha: 0.8),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '去核对',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: cs.onSecondaryContainer,
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: cs.onSecondaryContainer,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _todoEmptyHint({
    required Key key,
    required IconData icon,
    required String text,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Padding(
      key: key,
      padding: const EdgeInsets.symmetric(vertical: 28),
      child: Center(
        child: Column(
          children: [
            Icon(icon, size: 40, color: Colors.grey),
            const SizedBox(height: 10),
            Text(text, style: const TextStyle(color: Colors.grey)),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 10),
              FilledButton.tonalIcon(
                onPressed: onAction,
                icon: const Icon(Icons.add, size: 18),
                label: Text(actionLabel),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _todoSectionHeader(
    String title,
    IconData icon,
    Color color,
    int count, {
    Key? key,
    Widget? trailing,
    VoidCallback? onTap,
  }) {
    final row = Padding(
      padding: const EdgeInsets.fromLTRB(4, 10, 4, 6),
      child: Row(
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              '$title（$count）',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelLarge
                  ?.copyWith(color: color, fontWeight: FontWeight.w600),
            ),
          ),
          ?trailing,
        ],
      ),
    );
    if (onTap == null) return KeyedSubtree(key: key, child: row);
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: row,
    );
  }

  Widget _todoChip(String label, Color color, {IconData? icon}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 11, color: color),
            const SizedBox(width: 2),
          ],
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              color: color,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  Widget _todoCard(
    AppState s,
    Map<String, dynamic> t,
    bool done, {
    required DateTime now,
  }) {
    final isShared = t['owner_id'] == null;
    final isFocus = t['is_top_focus'] == 1;
    final cs = Theme.of(context).colorScheme;
    final timing = todoTiming(t, now);
    final isOverdue = !done && timing == TodoTiming.overdue;
    final isToday = !done && timing == TodoTiming.today;
    final dueText = formatTodoDue(t['due_date'], now, markOverdue: !done);
    final dueColor = isOverdue
        ? const Color(0xFFDC2626)
        : (isToday ? const Color(0xFFD97706) : Colors.grey);
    final badgeColor = isShared ? const Color(0xFFF59E0B) : cs.primary;
    final id = t['id'].toString();
    final busy = _todoBusy.contains(id);

    return _withHighlight(
      id,
      Card(
        key: ValueKey('todo-card-$id'),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: busy ? null : () => _toggleTodo(s, t),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 10, 6, 10),
            child: Row(
              children: [
                IconButton(
                  key: ValueKey('todo-toggle-$id'),
                  tooltip: done ? '标记为未完成' : '标记为完成',
                  onPressed: busy ? null : () => _toggleTodo(s, t),
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  constraints: const BoxConstraints(
                    minWidth: 36,
                    minHeight: 36,
                  ),
                  icon: busy
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2.2),
                        )
                      : Icon(
                          done
                              ? Icons.check_circle
                              : Icons.radio_button_unchecked,
                          color: done
                              ? const Color(0xFF10B981)
                              : (isOverdue
                                    ? const Color(0xFFDC2626)
                                    : (isFocus
                                          ? cs.primary
                                          : Colors.grey.shade400)),
                          size: 24,
                        ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t['title']?.toString() ?? '',
                        softWrap: true,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: done
                              ? FontWeight.normal
                              : FontWeight.w500,
                          decoration: done ? TextDecoration.lineThrough : null,
                          color: done ? Colors.grey : null,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          _todoChip(isShared ? '家庭共享' : '个人待办', badgeColor),
                          if (isFocus)
                            _todoChip('已置顶', cs.primary, icon: Icons.push_pin),
                          if (isOverdue)
                            _todoChip('已逾期', const Color(0xFFDC2626)),
                          if (dueText != null) ...[
                            Text(
                              dueText,
                              softWrap: true,
                              style: TextStyle(
                                fontSize: 11,
                                color: dueColor,
                                fontWeight: (isOverdue || isToday)
                                    ? FontWeight.w600
                                    : FontWeight.normal,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '删除待办',
                  icon: Icon(
                    Icons.delete_outline,
                    size: 20,
                    color: Colors.grey.shade500,
                  ),
                  onPressed: busy ? null : () => s.deleteItem('todos', id),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// v1.9 O7：待核对横幅（有本机待确认流水则滚动定位；否则进入统一核对页）。
  Widget _buildPendingBanner(int count) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        key: const ValueKey('ledger-pending-banner'),
        color: cs.tertiaryContainer,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () async {
            if (widget.state.pendingTransactions.length == count &&
                _pendingAnchorKey.currentContext != null) {
              _scrollToPending();
              return;
            }
            await Navigator.push<void>(
              context,
              MaterialPageRoute<void>(
                builder: (_) => ReconcilePage(state: widget.state),
              ),
            );
            if (!mounted) return;
            unawaited(widget.state.syncPendingPaymentReviews());
            unawaited(widget.state.refreshReconcileLight());
            unawaited(widget.state.syncAll());
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Icon(
                  Icons.pending_actions_outlined,
                  size: 20,
                  color: cs.onTertiaryContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '$count 笔待核对',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onTertiaryContainer,
                    ),
                  ),
                ),
                Text(
                  '去确认',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onTertiaryContainer.withValues(alpha: 0.85),
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: cs.onTertiaryContainer,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// v2.0：待核对交易卡片元信息（来源渠道解析 / 规则版本 / 置信度 / 候选分类；字段缺失容错）。
  String _pendingMetaLine(Map<String, dynamic> tx) {
    final src = categorySourceLabel(tx['category_source']);
    final note = (tx['note'] ?? '').toString();
    final ruleVer =
        RegExp(r'payment-rules-[\d.]+').firstMatch(note)?.group(0) ?? '';
    final confRaw = tx['category_confidence'];
    final double? conf = confRaw is num
        ? confRaw.toDouble()
        : (confRaw is String ? double.tryParse(confRaw.trim()) : null);
    final candRaw = tx['candidate_categories'];
    final candidates = candRaw is List
        ? candRaw
              .map((e) => e.toString().trim())
              .where((e) => e.isNotEmpty)
              .toList()
        : const <String>[];
    final parts = <String>[];
    if (src.isNotEmpty || tx['source'] == 'auto_notification') {
      parts.add('来源 ${src.isNotEmpty ? src : '解析'}');
    }
    if (ruleVer.isNotEmpty) parts.add('规则 $ruleVer');
    if (conf != null && conf.isFinite)
      parts.add('置信度 ${(conf.clamp(0.0, 1.0) * 100).round()}%');
    if (candidates.isNotEmpty) parts.add('候选 ${candidates.join('/')}');
    return parts.join(' · ');
  }

  /// v2.2 P1：待核对撤销 —— 单笔确认后 SnackBar 提供撤销，通过现有 saveTransaction
  /// 把 confirm_status 恢复为 pending（只写 confirm_status，不改其它字段）。
  Future<void> _confirmPendingTransaction(
    AppState s,
    Map<String, dynamic> tx,
  ) async {
    final id = tx['id']?.toString() ?? '';
    if (id.isEmpty) return;
    try {
      await s.confirmTransaction(tx);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('确认失败：$e')));
      }
      return;
    }
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: const Text('已确认入账'),
        action: SnackBarAction(
          key: ValueKey('ledger-undo-confirm-$id'),
          label: '撤销',
          onPressed: () async {
            try {
              await s.saveTransaction({'id': id, 'confirm_status': 'pending'});
              if (!mounted) return;
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('已撤销确认，恢复为待核对')));
            } catch (e) {
              if (!mounted) return;
              ScaffoldMessenger.of(context)
                  .showSnackBar(SnackBar(content: Text('撤销失败：$e')));
            }
          },
        ),
      ),
    );
  }

  Future<void> _confirmAllPending(
    AppState s,
    List<Map<String, dynamic>> pending,
  ) async {
    if (pending.isEmpty || _confirmAllBusy) return;
    setState(() => _confirmAllBusy = true);
    final confirmedIds = <String>[];
    for (final tx in pending) {
      final id = tx['id']?.toString() ?? '';
      try {
        await s.confirmTransaction(tx);
        if (id.isNotEmpty) confirmedIds.add(id);
      } catch (_) {
        // 单条失败不阻塞其余条目
      }
    }
    if (!mounted) return;
    setState(() => _confirmAllBusy = false);
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text('已确认 ${confirmedIds.length} 笔待核对'),
        action: confirmedIds.isEmpty
            ? null
            : SnackBarAction(
                key: const ValueKey('ledger-undo-confirm-all'),
                label: '撤销',
                onPressed: () async {
                  var reverted = 0;
                  for (final id in confirmedIds) {
                    try {
                      await s.saveTransaction({
                        'id': id,
                        'confirm_status': 'pending',
                      });
                      reverted += 1;
                    } catch (_) {
                      // 单条回退失败不影响其余条目
                    }
                  }
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('已撤销 $reverted 笔确认，恢复为待核对')),
                  );
                },
              ),
      ),
    );
  }

  Future<void> _rejectTransactionAsBill(
    AppState s,
    Map<String, dynamic> tx,
  ) async {
    try {
      await s.rejectTransactionAsBill(tx);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已删除并拉黑该来源，后续同类通知不再入账')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('操作失败：$e')));
      }
    }
  }

  void _scrollToPending() {
    final ctx = _pendingAnchorKey.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.12,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
      return;
    }
    if (!_ledgerScrollCtrl.hasClients) return;
    final pos = _ledgerScrollCtrl.position;
    final target = 220.0
        .clamp(pos.minScrollExtent, pos.maxScrollExtent)
        .toDouble();
    _ledgerScrollCtrl.animateTo(
      target,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
  }

  Widget _buildLedger(AppState s) {
    final cs = Theme.of(context).colorScheme;
    final pendingMine = List<Map<String, dynamic>>.of(s.pendingTransactions)
      ..sort(_compareTxDesc);
    // v2.3 B1：待核对总数统一由 reconcileBoard 计算（本机通知优先、按明确关联去重，
    // 纯同步重试/已删/已结/他人不计），与核对页、待办卡、首页摘要共用同一数据源。
    final pendingTotal = s.pendingReviewCount;
    final confirmed =
        s.transactions.where((tx) => tx['confirm_status'] != 'pending').toList()
          ..sort(_compareTxDesc);
    final today = DateTime.now();
    final todayStart = DateTime(today.year, today.month, today.day);
    final window = _ledgerPeriodWindow(todayStart);

    // v2.5.5：按所选周期（按日 / 按周 / 按月 / 全部）过滤，保证汇总、图表与明细列表同源联动。
    final scopeConfirmed = _ledgerScope == 'all'
        ? confirmed
        : confirmed.where((tx) => ledgerTxMatchesScope(tx, _ledgerScope)).toList();
    final periodScoped = window.start == null || window.end == null
        ? scopeConfirmed
        : scopeConfirmed.where((tx) {
            final at = parseLedgerTimestamp(tx['occurred_at'])?.toLocal();
            if (at == null) return false;
            return !at.isBefore(window.start!) && at.isBefore(window.end!);
          }).toList();

    final filtered = periodScoped.where((tx) {
      switch (_ledgerFilter) {
        case 'expense':
          return !_isPositiveTx(tx);
        case 'income':
          return _isPositiveTx(tx);
        default:
          return true;
      }
    }).toList();
    final visible = _ledgerQuery.trim().isEmpty
        ? filtered
        : filtered
              .where((tx) => ledgerTransactionMatchesQuery(tx, _ledgerQuery))
              .toList();

    double totalExpense = 0;
    double totalIncome = 0;
    for (final tx in visible) {
      final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
      if (_isPositiveTx(tx)) {
        totalIncome += amt;
      } else {
        totalExpense += amt;
      }
    }
    final balance = totalIncome - totalExpense;

    // 选中月份预算（按月模式匹配所选月份，其余模式匹配当前自然月）
    final activeMonthKey = _ledgerPeriod == _LedgerPeriodMode.month
        ? '${_ledgerAnchor.year.toString().padLeft(4, '0')}-${_ledgerAnchor.month.toString().padLeft(2, '0')}'
        : monthKeyLocal(today);
    double monthExpense = 0;
    for (final tx in confirmed) {
      if (_isPositiveTx(tx)) continue;
      final at = parseLedgerTimestamp(tx['occurred_at'])?.toLocal();
      if (at == null || monthKeyLocal(at) != activeMonthKey) continue;
      monthExpense += (tx['amount'] as num?)?.toDouble() ?? 0;
    }

    // 7日柱状图：按周模式显示该周周一~周日；其余模式显示截至锚点日（不超过今天）的近7日
    final DateTime chartStartDay =
        _ledgerPeriod == _LedgerPeriodMode.week && window.start != null
        ? window.start!
        : (() {
            final endRef = _ledgerPeriod == _LedgerPeriodMode.day
                ? DateTime(
                    _ledgerAnchor.year,
                    _ledgerAnchor.month,
                    _ledgerAnchor.day,
                  )
                : todayStart;
            return endRef.subtract(const Duration(days: 6));
          })();
    final sevenDayTotals = List<double>.filled(7, 0);
    for (final tx in confirmed) {
      if (_isPositiveTx(tx)) continue;
      final at = parseLedgerTimestamp(tx['occurred_at'])?.toLocal();
      if (at == null) continue;
      final day = DateTime(at.year, at.month, at.day);
      final diff = day.difference(chartStartDay).inDays;
      if (diff >= 0 && diff < 7) {
        final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
        sevenDayTotals[diff] += amt;
      }
    }
    final sevenDayPoints = <DailyExpensePoint>[
      for (var i = 0; i < 7; i++)
        () {
          final d = chartStartDay.add(Duration(days: i));
          return DailyExpensePoint(
            date: d,
            label: '${d.day}',
            amount: sevenDayTotals[i],
            isToday: d == todayStart,
          );
        }(),
    ];
    final currentOwnerId = s.currentMember?['id']?.toString() ?? '';
    final dupGroups = findDuplicateGroups(s.transactions)
        .where(
          (g) => !isDuplicateGroupIgnored(
            g,
            s.ignoredDuplicateFingerprints,
            fallbackOwnerId: currentOwnerId,
          ),
        )
        .toList();

    // 金融风总览数据：今日支出 + 选中7日柱 + 预算汇总
    final todayKey = appFormatYmd(todayStart);
    double todayExpense = 0;
    for (final tx in confirmed) {
      if (_isPositiveTx(tx)) continue;
      final at = parseLedgerTimestamp(tx['occurred_at'])?.toLocal();
      if (at != null && appFormatYmd(at) == todayKey) {
        todayExpense += (tx['amount'] as num?)?.toDouble() ?? 0;
      }
    }
    final activeSevenDay =
        _selectedSevenDay ??
        sevenDayPoints.firstWhere(
          (p) => p.isToday,
          orElse: () => sevenDayPoints.last,
        );
    final monthBudgets = s.budgets
        .where((b) => b['month'] == activeMonthKey)
        .toList();
    final expenseMap = s.currentMonthExpenseByCategory;
    double budgetLimitTotal = 0;
    double budgetSpentTotal = 0;
    for (final b in monthBudgets) {
      final cat = (b['category'] ?? '总预算').toString();
      budgetLimitTotal += (b['amount'] as num?)?.toDouble() ?? 0;
      budgetSpentTotal += activeMonthKey == s.currentMonthKey
          ? (expenseMap[cat] ?? 0)
          : 0;
    }
    if (monthBudgets.any(
          (b) =>
              (b['category'] ?? '') == '总预算' || (b['category'] ?? '') == '全部',
        ) ||
        activeMonthKey != s.currentMonthKey) {
      final totalB = monthBudgets.where(
        (b) => (b['category'] ?? '') == '总预算' || (b['category'] ?? '') == '全部',
      );
      if (totalB.isNotEmpty) {
        budgetLimitTotal =
            (totalB.first['amount'] as num?)?.toDouble() ?? budgetLimitTotal;
      }
      budgetSpentTotal = monthExpense;
    }

    // 30 条窗口分页：默认仅构建前 30 条流水，滚动到底或点「加载更多」续拉，避免 500+ 条全量建树卡顿。
    final pagedVisible = visible.length > _ledgerPageLimit
        ? visible.sublist(0, _ledgerPageLimit)
        : visible;
    _lastLedgerVisibleCount = visible.length;
    double familyExpSum = 0;
    double personalExpSum = 0;
    for (final tx in periodScoped) {
      if (_isPositiveTx(tx)) continue;
      final a = ((tx['amount'] as num?) ?? 0).toDouble();
      if (isTxSharedWithFamily(tx)) {
        familyExpSum += a;
      } else {
        personalExpSum += a;
      }
    }
    final summaryMatchesWindow =
        _serverLedgerSummary != null && _serverLedgerSummaryKey == _ledgerSummaryWindowKey;
    final displayFamilyExp = summaryMatchesWindow
        ? ((_serverLedgerSummary!['family_expense'] as num?)?.toDouble() ?? familyExpSum)
        : familyExpSum;
    final displayPersonalExp = summaryMatchesWindow
        ? ((_serverLedgerSummary!['personal_expense'] as num?)?.toDouble() ?? personalExpSum)
        : personalExpSum;

    // 按本地日期分组（分页窗口内分组）：默认仅展开今天，其他日期点击展开/收起
    final dateGroups = <String, List<Map<String, dynamic>>>{};
    final groupOrder = <String>[];
    for (final tx in pagedVisible) {
      final occurred = (tx['occurred_at'] ?? '').toString();
      final parsedAt = parseLedgerTimestamp(occurred)?.toLocal();
      final key = parsedAt != null
          ? appFormatYmd(parsedAt)
          : (occurred.length >= 10 ? occurred.substring(0, 10) : '未知日期');
      if (!dateGroups.containsKey(key)) {
        dateGroups[key] = <Map<String, dynamic>>[];
        groupOrder.add(key);
      }
      dateGroups[key]!.add(tx);
    }
    const weekdayNames = ['一', '二', '三', '四', '五', '六', '日'];
    String friendlyDateTitle(String ymd) {
      if (ymd == todayKey) return '今天';
      final yesterdayKey = appFormatYmd(
        todayStart.subtract(const Duration(days: 1)),
      );
      if (ymd == yesterdayKey) return '昨天';
      final dt = DateTime.tryParse(ymd);
      if (dt == null) return ymd;
      final wd = weekdayNames[(dt.weekday - 1).clamp(0, 6)];
      final prefix = dt.year == todayStart.year ? '' : '${dt.year}年';
      return '$prefix${dt.month}月${dt.day}日 周$wd';
    }

    return ListView(
      key: const Key('ledger-list'),
      controller: _ledgerScrollCtrl,
      padding: EdgeInsets.fromLTRB(12, 4, 12, _listBottomPadding()),
      children: [
        // 金融风财务总览主卡（本月/今日/累计金额 + 内联7日图 + 预算进度条）
        Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.fromLTRB(16, 12, 14, 12),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [
                Color.alphaBlend(
                  Colors.black.withValues(alpha: 0.28),
                  cs.primary,
                ),
                Color.alphaBlend(
                  Colors.black.withValues(alpha: 0.56),
                  cs.primary,
                ),
              ],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(
                color: cs.primary.withValues(alpha: 0.18),
                blurRadius: 14,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 顶部周期切换条（按日 / 按周 / 按月 / 全部）+ 设预算 / 隐藏金额
              Row(
                children: [
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.all(2),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        children: [
                          for (final m in _LedgerPeriodMode.values)
                            Expanded(
                              child: GestureDetector(
                                key: ValueKey('ledger-period-${m.name}'),
                                onTap: () {
                                  if (m == _LedgerPeriodMode.custom) {
                                    unawaited(_showCustomRangeSheet());
                                    return;
                                  }
                                  setState(() {
                                    _ledgerPeriod = m;
                                    _selectedSevenDay = null;
                                  });
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: _ledgerPeriod == m
                                        ? Colors.white.withValues(alpha: 0.92)
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  alignment: Alignment.center,
                                  child: Text(
                                    m.label,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: _ledgerPeriod == m
                                          ? Color.alphaBlend(
                                              Colors.black.withValues(
                                                alpha: 0.35,
                                              ),
                                              cs.primary,
                                            )
                                          : Colors.white.withValues(
                                              alpha: 0.85,
                                            ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: s.isConfigured ? _setBudgetDialog : null,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        monthBudgets.isEmpty ? '设预算' : '改预算',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: _hideTotals ? '显示汇总金额' : '隐藏汇总金额',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => setState(() => _hideTotals = !_hideTotals),
                    icon: Icon(
                      _hideTotals
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                      size: 18,
                      color: Colors.white.withValues(alpha: 0.9),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              // 周期翻页条（< 2026年12月 · 本月 > + 回今天）
              Row(
                children: [
                  if (_ledgerPeriod != _LedgerPeriodMode.all)
                    InkWell(
                      key: const ValueKey('ledger-period-prev'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => _shiftLedgerAnchor(-1),
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(
                          Icons.chevron_left_rounded,
                          size: 20,
                          color: Colors.white.withValues(alpha: 0.9),
                        ),
                      ),
                    ),
                  Flexible(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: _ledgerPeriod == _LedgerPeriodMode.custom
                          ? _showCustomRangeSheet
                          : null,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 2,
                          vertical: 1,
                        ),
                        child: Text(
                          _ledgerPeriod == _LedgerPeriodMode.custom
                              ? '${window.title} ▾'
                              : window.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.94),
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (_ledgerPeriod != _LedgerPeriodMode.all)
                    InkWell(
                      key: const ValueKey('ledger-period-next'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => _shiftLedgerAnchor(1),
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(
                          Icons.chevron_right_rounded,
                          size: 20,
                          color: Colors.white.withValues(alpha: 0.9),
                        ),
                      ),
                    ),
                  if (!window.isCurrent) ...[
                    const SizedBox(width: 6),
                    InkWell(
                      borderRadius: BorderRadius.circular(999),
                      onTap: () => setState(() {
                        _ledgerAnchor = DateTime.now();
                        _selectedSevenDay = null;
                      }),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: const Text(
                          '回今天',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    flex: 5,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          window.metricLabel,
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.72),
                            fontSize: 11,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _hideTotals
                              ? '••••'
                              : '¥${formatMoney(totalExpense)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 30,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.6,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(height: 4),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.13),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            _hideTotals
                                ? '今日 ••••'
                                : '今日支出 ¥${formatMoney(todayExpense)} · ${visible.length} 笔',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 5,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        // 内联显示选中的某一天金额（彻底移除底部黑框 SnackBar）
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            _hideTotals
                                ? '近7日 ••••'
                                : '${activeSevenDay.isToday ? '今日' : '${activeSevenDay.date.month}/${activeSevenDay.date.day}'} · ¥${formatMoney(activeSevenDay.amount)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        if (_hideTotals)
                          const Text(
                            '••••',
                            style: TextStyle(color: Colors.white),
                          )
                        else
                          LedgerSevenDayMiniChart(
                            points: sevenDayPoints,
                            onTapDay: (p) {
                              final tappedKey = appFormatYmd(p.date);
                              setState(() {
                                _selectedSevenDay = p;
                                if (tappedKey == todayKey) {
                                  _todayCollapsed = false;
                                } else {
                                  _expandedLedgerDays.add(tappedKey);
                                }
                              });
                            },
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Divider(height: 1, color: Colors.white.withValues(alpha: 0.14)),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '周期支出',
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.72),
                            fontSize: 10.5,
                          ),
                        ),
                        Text(
                          _hideTotals
                              ? '••••'
                              : '¥${formatMoney(totalExpense)}',
                          key: const ValueKey('ledger-total-expense'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '周期收入',
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.72),
                            fontSize: 10.5,
                          ),
                        ),
                        Text(
                          _hideTotals ? '••••' : '¥${formatMoney(totalIncome)}',
                          key: const ValueKey('ledger-total-income'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '周期结余',
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.72),
                            fontSize: 10.5,
                          ),
                        ),
                        Text(
                          _hideTotals
                              ? '••••'
                              : '${balance >= 0 ? '+' : '-'}¥${formatMoney(balance.abs())}',
                          key: const ValueKey('ledger-total-balance'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (monthBudgets.isNotEmpty &&
                  budgetLimitTotal > 0 &&
                  !_hideTotals) ...[
                const SizedBox(height: 10),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: s.isConfigured ? _setBudgetDialog : null,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            '本月预算',
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.78),
                              fontSize: 11,
                            ),
                          ),
                          const Spacer(),
                          Text(
                            '¥${budgetSpentTotal.toStringAsFixed(0)} / ¥${budgetLimitTotal.toStringAsFixed(0)}${budgetSpentTotal > budgetLimitTotal ? '（已超支）' : ''}',
                            style: TextStyle(
                              color: budgetSpentTotal > budgetLimitTotal
                                  ? const Color(0xFFFCA5A5)
                                  : Colors.white.withValues(alpha: 0.92),
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(99),
                        child: LinearProgressIndicator(
                          value: (budgetSpentTotal / budgetLimitTotal).clamp(
                            0.0,
                            1.0,
                          ),
                          minHeight: 5,
                          backgroundColor: Colors.white.withValues(alpha: 0.18),
                          valueColor: AlwaysStoppedAnimation<Color>(
                            budgetSpentTotal > budgetLimitTotal
                                ? const Color(0xFFF87171)
                                : const Color(0xFF6EE7B7),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 8, left: 2, right: 2),
          child: Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                      decoration: BoxDecoration(
                        color: const Color(0xFFE0F2FE),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '家庭公账 ¥${formatMoney(_hideTotals ? 0 : displayFamilyExp)}',
                        maxLines: 1,
                        style: const TextStyle(fontSize: 11.5, color: Color(0xFF0369A1), fontWeight: FontWeight.w600),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF3E8FF),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '个人支出 ¥${formatMoney(_hideTotals ? 0 : displayPersonalExp)}',
                        maxLines: 1,
                        style: const TextStyle(fontSize: 11.5, color: Color(0xFF6D28D9), fontWeight: FontWeight.w600),
                      ),
                    ),
                    if (!_ledgerQuery.trim().isNotEmpty)
                      InkWell(
                        key: const ValueKey('ledger-summary-search-entry'),
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => _openLedgerSearchPage(s),
                        child: const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          child: Text(
                            '搜索账单 ›',
                            maxLines: 1,
                            style: TextStyle(fontSize: 12, color: Color(0xFF1D4ED8), fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        _buildLedgerShortcuts(s),
        // v1.9 O7 / P1：待核对横幅置顶，点击滚动到待确认分区。
        if (pendingTotal > 0) _buildPendingBanner(pendingTotal),
        // 自动记账异常与中断漏记补录卡片（检测到中断 >=2h 直接提示并给出手动补录/导入账单入口）
        AutoRecordHealthBanner(
          service: widget.healthBannerService,
          onManualAdd: s.isConfigured ? _addTransactionDialog : null,
          onImportBills: () => Navigator.push(
            context,
            MaterialPageRoute<void>(builder: (_) => BillImportPage(state: s)),
          ),
        ),
        _buildLedgerFilterBar(confirmed),
        // v1.9 O7：待确认分区上移并加锚点，横幅点击可定位；待核对条目首屏可见。
        if (pendingMine.isNotEmpty) ...[
          KeyedSubtree(
            key: _pendingAnchorKey,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '待确认自动记账',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('ledger-confirm-all-pending'),
                    onPressed: _confirmAllBusy
                        ? null
                        : () => _confirmAllPending(s, pendingMine),
                    child: const Text('全部确认'),
                  ),
                ],
              ),
            ),
          ),
          ...pendingMine.map((tx) {
            final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
            final isRefund = _isRefundTx(tx);
            final isPositive = _isPositiveTx(tx);
            final catRaw = (tx['category'] ?? '').toString().trim();
            final catLabel = isRefund
                ? '退款'
                : (catRaw.isEmpty ? '待分类' : catRaw);
            final txId = tx['id'].toString();
            final meta = _pendingMetaLine(tx);
            final noteText = (tx['note'] ?? '').toString();
            return Card(
              key: ValueKey('ledger-pending-$txId'),
              color: Theme.of(context).colorScheme.secondaryContainer,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '$catLabel ${isPositive ? '+' : '-'}¥${formatMoney(amt)}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: isRefund
                                ? const TextStyle(
                                    color: Color(0xFF10B981),
                                    fontWeight: FontWeight.w600,
                                  )
                                : const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                    if (noteText.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          noteText,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12.5),
                        ),
                      ),
                    if (meta.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          meta,
                          key: ValueKey('ledger-pending-meta-$txId'),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: Theme.of(context)
                                .colorScheme
                                .onSecondaryContainer
                                .withValues(alpha: 0.8),
                          ),
                        ),
                      ),
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 4,
                      children: [
                        TextButton(
                          key: ValueKey('ledger-not-bill-$txId'),
                          onPressed: () => _rejectTransactionAsBill(s, tx),
                          child: const Text('这不是账单'),
                        ),
                        TextButton(
                          key: ValueKey('ledger-ignore-pending-$txId'),
                          onPressed: () => s.deleteItem('transactions', txId),
                          child: const Text('忽略'),
                        ),
                        FilledButton(
                          key: ValueKey('ledger-confirm-pending-$txId'),
                          onPressed: () => _confirmPendingTransaction(s, tx),
                          child: const Text('确认'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          }),
        ],
        if (dupGroups.isNotEmpty) _buildDuplicateBanner(dupGroups),
        if (s.isAdmin && s.showAdminFamilyLedger && s.adminFamilyTx != null)
          Card(
            color: Theme.of(context).colorScheme.tertiaryContainer,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '管理员 · 家庭整合账单（侧边栏已开启）',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '全家合计：支出 ¥${((s.adminFamilyTx!['total_expense'] as num?) ?? 0).toStringAsFixed(2)} · 收入 ¥${((s.adminFamilyTx!['total_income'] as num?) ?? 0).toStringAsFixed(2)}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  ...((s.adminFamilyTx!['by_member'] as List<dynamic>? ?? []).map((
                    m,
                  ) {
                    final mm = m as Map<String, dynamic>;
                    return Text(
                      '· ${mm['member_name']}：支出 ¥${((mm['expense'] as num?) ?? 0).toStringAsFixed(2)} / 收入 ¥${((mm['income'] as num?) ?? 0).toStringAsFixed(2)}（${mm['count']}笔）',
                      style: const TextStyle(fontSize: 12),
                    );
                  })),
                ],
              ),
            ),
          ),
        if (visible.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 40),
            child: Center(
              child: Text(
                confirmed.isEmpty
                    ? '暂无个人账单，点右下角 + 手动记账或拍照 AI 识图记账'
                    : (_ledgerQuery.trim().isNotEmpty
                          ? '没有匹配「${_ledgerQuery.trim()}」的账单'
                          : '当前筛选下暂无账单'),
                textAlign: TextAlign.center,
              ),
            ),
          )
        else ...[
          for (final dayKey in groupOrder)
            () {
              final dayTxs = dateGroups[dayKey]!;
              final isTodayGroup = dayKey == todayKey;
              final forceOpen =
                  _ledgerPeriod == _LedgerPeriodMode.day ||
                  _ledgerQuery.trim().isNotEmpty ||
                  (widget.highlightId != null &&
                      dayTxs.any(
                        (t) => t['id']?.toString() == widget.highlightId,
                      ));
              final expanded =
                  forceOpen ||
                  (isTodayGroup
                      ? !_todayCollapsed
                      : _expandedLedgerDays.contains(dayKey));
              double dayExp = 0;
              double dayInc = 0;
              for (final t in dayTxs) {
                final a = (t['amount'] as num?)?.toDouble() ?? 0;
                if (_isPositiveTx(t)) {
                  dayInc += a;
                } else {
                  dayExp += a;
                }
              }
              return Container(
                margin: const EdgeInsets.only(bottom: 8),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: cs.outlineVariant.withValues(alpha: 0.35),
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: [
                    InkWell(
                      key: ValueKey('ledger-day-$dayKey'),
                      onTap: () => setState(() {
                        if (isTodayGroup) {
                          _todayCollapsed = !_todayCollapsed;
                        } else if (_expandedLedgerDays.contains(dayKey)) {
                          _expandedLedgerDays.remove(dayKey);
                        } else {
                          _expandedLedgerDays.add(dayKey);
                        }
                      }),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: Text(
                                      friendlyDateTitle(dayKey),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w700,
                                        color: isTodayGroup
                                            ? cs.primary
                                            : cs.onSurface,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    '${dayTxs.length} 笔',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (!_hideTotals && (dayExp > 0 || dayInc > 0))
                              Flexible(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerRight,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (dayExp > 0)
                                        Text(
                                          '-¥${formatMoney(dayExp)}',
                                          style: const TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.w700,
                                            color: Color(0xFFE11D48),
                                            fontFeatures: [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      if (dayInc > 0) ...[
                                        if (dayExp > 0)
                                          const SizedBox(width: 8),
                                        Text(
                                          '+¥${formatMoney(dayInc)}',
                                          style: const TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: Color(0xFF10B981),
                                            fontFeatures: [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            const SizedBox(width: 4),
                            Icon(
                              expanded
                                  ? Icons.keyboard_arrow_up_rounded
                                  : Icons.keyboard_arrow_down_rounded,
                              size: 20,
                              color: cs.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (expanded) ...[
                      Divider(
                        height: 1,
                        color: cs.outlineVariant.withValues(alpha: 0.3),
                      ),
                      for (var idx = 0; idx < dayTxs.length; idx++)
                        () {
                          final tx = dayTxs[idx];
                          final isRefund = _isRefundTx(tx);
                          final isPositive = _isPositiveTx(tx);
                          final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
                          final cat = isRefund
                              ? '退款'
                              : (tx['category'] ?? '其他').toString();
                          final rawCatTrim = (tx['category'] ?? '')
                              .toString()
                              .trim();
                          final srcLabel = rawCatTrim.isNotEmpty && !isRefund
                              ? categorySourceLabel(tx['category_source'])
                              : '';
                          final note = (tx['note'] ?? '').toString();
                          final occurred = (tx['occurred_at'] ?? '').toString();
                          final parsedAt = parseLedgerTimestamp(occurred)
                              ?.toLocal();
                          final timeLabel =
                              parsedAt != null &&
                                  (occurred.contains('T') ||
                                      occurred.contains(':'))
                              ? '${parsedAt.hour.toString().padLeft(2, '0')}:${parsedAt.minute.toString().padLeft(2, '0')}'
                              : dayKey;
                          final txId = tx['id'].toString();
                          final style = isRefund
                              ? (
                                  Icons.assignment_return_outlined,
                                  const Color(0xFF10B981),
                                )
                              : _categoryStyle(cat, isPositive);
                          final compactBtnStyle = TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            minimumSize: const Size(0, 28),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          );
                          return Column(
                            children: [
                              if (idx > 0)
                                Divider(
                                  height: 1,
                                  indent: 58,
                                  endIndent: 12,
                                  color: cs.outlineVariant.withValues(
                                    alpha: 0.28,
                                  ),
                                ),
                              _withHighlight(
                                txId,
                                InkWell(
                                  key: ValueKey('ledger-tx-$txId'),
                                  onTap: () => _openTxnDetail(s, tx),
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      12,
                                      9,
                                      8,
                                      4,
                                    ),
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            top: 2,
                                          ),
                                          child: CircleAvatar(
                                            radius: 18,
                                            backgroundColor: style.$2
                                                .withValues(alpha: 0.14),
                                            child: Icon(
                                              style.$1,
                                              color: style.$2,
                                              size: 18,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Expanded(
                                                    child: Text(
                                                      note.isNotEmpty
                                                          ? note
                                                          : cat,
                                                      style: const TextStyle(
                                                        fontWeight:
                                                            FontWeight.w600,
                                                        fontSize: 14.5,
                                                      ),
                                                      maxLines: 2,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  Text(
                                                    '${isPositive ? '+' : '-'}¥${formatMoney(amt)}',
                                                    style: TextStyle(
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      fontSize: 15.5,
                                                      fontFeatures: const [
                                                        FontFeature.tabularFigures(),
                                                      ],
                                                      color: isPositive
                                                          ? const Color(
                                                              0xFF10B981,
                                                            )
                                                          : const Color(
                                                              0xFFE11D48,
                                                            ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              Row(
                                                children: [
                                                  Expanded(
                                                    child: Row(
                                                      children: [
                                                        Container(
                                                          margin: const EdgeInsets.only(right: 5),
                                                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                                          decoration: BoxDecoration(
                                                            color: isTxSharedWithFamily(tx) ? const Color(0xFFE0F2FE) : const Color(0xFFF3E8FF),
                                                            borderRadius: BorderRadius.circular(4),
                                                          ),
                                                          child: Text(
                                                            isTxSharedWithFamily(tx) ? '家庭' : '个人',
                                                            style: TextStyle(
                                                              fontSize: 9.5,
                                                              color: isTxSharedWithFamily(tx) ? const Color(0xFF0369A1) : const Color(0xFF6D28D9),
                                                            ),
                                                          ),
                                                        ),
                                                        Expanded(
                                                          child: Text(
                                                            '$cat · $timeLabel${srcLabel.isNotEmpty ? ' · $srcLabel' : ''}',
                                                            maxLines: 1,
                                                            overflow: TextOverflow.ellipsis,
                                                            style: TextStyle(
                                                              fontSize: 11.5,
                                                              color: cs.onSurfaceVariant,
                                                            ),
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                  TextButton(
                                                    key: ValueKey(
                                                      'ledger-edit-$txId',
                                                    ),
                                                    style: compactBtnStyle,
                                                    onPressed: () =>
                                                        _addTransactionDialog(
                                                          editing: tx,
                                                        ),
                                                    child: const Text(
                                                      '编辑',
                                                      style: TextStyle(
                                                        fontSize: 11.5,
                                                      ),
                                                    ),
                                                  ),
                                                  TextButton(
                                                    key: ValueKey(
                                                      'ledger-delete-$txId',
                                                    ),
                                                    style: compactBtnStyle,
                                                    onPressed: () =>
                                                        _deleteTransaction(
                                                          s,
                                                          tx,
                                                        ),
                                                    child: const Text(
                                                      '删除',
                                                      style: TextStyle(
                                                        fontSize: 11.5,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          );
                        }(),
                    ],
                  ],
                ),
              );
            }(),
        ],
        if (visible.length > pagedVisible.length)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Center(
              child: OutlinedButton(
                key: const ValueKey('ledger-load-more'),
                onPressed: () => setState(() => _ledgerPageLimit += 30),
                child: Text('加载更多（已显示 ${pagedVisible.length} / ${visible.length} 笔）'),
              ),
            ),
          ),
        // 自动记账健康与保活入口收至页尾，正常时不占用首屏视觉焦点
        const SizedBox(height: 6),
        AutoRecordGuideEntry(service: widget.healthBannerService),
      ],
    );
  }

  Widget _buildGoals(AppState s) {
    return ListView.builder(
      padding: EdgeInsets.fromLTRB(12, 6, 12, _listBottomPadding()),
      itemCount: s.goals.length + 1,
      itemBuilder: (_, i) {
        if (i == 0) return GoalLinks(s, (key) => _addGoalDialog(preset: key));
        final g = s.goals[i - 1];
        final kind = g['goal_type']?.toString();
        final kindName = switch (kind) {
          'finance' => '个人结余',
          'milestone' => '里程碑',
          'sleep' => '睡眠达标',
          'screen' => '屏幕控制',
          _ => '目标',
        };
        final cur = (g['current_value'] as num?)?.toDouble() ?? 0;
        final target = (g['target_value'] as num?)?.toDouble() ?? 1;
        final progress = target > 0 ? (cur / target).clamp(0.0, 1.0) : 0.0;
        return Card(
          child: ListTile(
            leading: CircleAvatar(
              child: FittedBox(child: Text('${(progress * 100).round()}%')),
            ),
            title: Text(g['title']?.toString() ?? ''),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 6),
                LinearProgressIndicator(value: progress),
                if (progress < 1 && s.isConfigured)
                  TextButton.icon(
                    icon: const Icon(Icons.add_task, size: 16),
                    label: Text(switch (kind) {
                      'finance' => '查看记账',
                      'sleep' || 'screen' => '查看健康记录',
                      _ => '安排下一步',
                    }),
                    onPressed: () {
                      if (kind == 'finance') {
                        setState(() => _tab = 1);
                        return;
                      }
                      if (kind == 'sleep' || kind == 'screen') {
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => HealthPage(state: s),
                          ),
                        );
                        return;
                      }
                      _addTodoDialog(
                        initial: '${g['title']} · ',
                        goalId: g['id']?.toString(),
                      );
                    },
                  ),
                const SizedBox(height: 4),
                Text(
                  '${cur.toStringAsFixed(0)} / ${target.toStringAsFixed(0)} ${g['unit'] ?? ''} · $kindName',
                ),
              ],
            ),
            trailing: IconButton(
              icon: const Icon(Icons.delete_outline, size: 20),
              onPressed: () async {
                final sure = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('删除目标？'),
                    content: Text('${g['title']}'),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('取消'),
                      ),
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('删除'),
                      ),
                    ],
                  ),
                );
                if (sure == true && mounted)
                  await s.deleteItem('goals', g['id'].toString());
              },
            ),
          ),
        );
      },
    );
  }

  Widget _buildBudgetCard(AppState s) {
    final month = s.currentMonthKey;
    final monthBudgets = s.budgets.where((b) => b['month'] == month).toList();
    final expenseMap = s.currentMonthExpenseByCategory;
    final cs = Theme.of(context).colorScheme;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.pie_chart_outline, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                Text(
                  '$month 月度预算',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: s.isConfigured ? _setBudgetDialog : null,
                  icon: const Icon(Icons.tune, size: 16),
                  label: const Text('设预算'),
                ),
              ],
            ),
            if (_hideTotals && monthBudgets.isNotEmpty)
              const Text("••••")
            else if (monthBudgets.isEmpty)
              const Text(
                '未设置本月预算，点击右上角「设预算」可开启分类超支预警',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              )
            else
              ...monthBudgets.map((b) {
                final cat = (b['category'] ?? '总预算').toString();
                final limit = (b['amount'] as num?)?.toDouble() ?? 1;
                final spent = expenseMap[cat] ?? 0;
                final ratio = limit > 0 ? (spent / limit).clamp(0.0, 1.0) : 0.0;
                final over = spent > limit;
                final warn = !over && spent >= limit * 0.8;
                final barColor = over
                    ? cs.error
                    : (warn ? Colors.orange : cs.primary);

                return Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            cat,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          const Spacer(),
                          Text(
                            '¥${spent.toStringAsFixed(0)} / ¥${limit.toStringAsFixed(0)}${over ? '（已超支!）' : (warn ? '（将超支）' : '')}',
                            style: TextStyle(
                              fontSize: 12,
                              color: over
                                  ? cs.error
                                  : (warn ? Colors.orange : null),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(
                          value: ratio,
                          minHeight: 6,
                          color: barColor,
                        ),
                      ),
                    ],
                  ),
                );
              }),
          ],
        ),
      ),
    );
  }

  Future<void> _setBudgetDialog() async {
    final amtCtrl = TextEditingController(text: '2000');
    String cat = '总预算';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text('设置 ${widget.state.currentMonthKey} 预算'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: ['总预算', '餐饮', '交通', '日用', '娱乐', '购物'].map((c) {
                  return ChoiceChip(
                    label: Text(c),
                    selected: cat == c,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => setS(() => cat = c),
                  );
                }).toList(),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: amtCtrl,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: const InputDecoration(
                  labelText: '预算金额',
                  prefixText: '¥ ',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    final val = double.tryParse(amtCtrl.text.trim());
    if (ok == true && val != null && val > 0) {
      await widget.state.upsertBudget(
        month: widget.state.currentMonthKey,
        category: cat,
        amount: val,
      );
    }
  }

  Widget _buildInboxFilterBar(
    Map<InboxOrganizeStatus, List<Map<String, dynamic>>> buckets,
    InboxOrganizeStatus selected,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
      child: Row(
        children: [
          for (final status in InboxOrganizeStatus.values)
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: _inboxFilterTab(
                  status,
                  '${inboxOrganizeStatusLabel(status)} ${buckets[status]!.length}',
                  status == selected,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _inboxFilterTab(
    InboxOrganizeStatus status,
    String label,
    bool selected,
  ) {
    final cs = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        color: selected ? cs.primaryContainer : cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          key: ValueKey('inbox-filter-${kInboxOrganizeStatusValues[status]}'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => setState(() => _inboxFilter = status),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected ? cs.onPrimaryContainer : cs.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _inboxStatusBadge(InboxOrganizeStatus status, String id) {
    final cs = Theme.of(context).colorScheme;
    final (Color bg, Color fg) = switch (status) {
      InboxOrganizeStatus.pending => (
        cs.secondaryContainer,
        cs.onSecondaryContainer,
      ),
      InboxOrganizeStatus.processing => (
        Colors.orange.withValues(alpha: .16),
        Colors.orange.shade800,
      ),
      InboxOrganizeStatus.done => (
        Colors.green.withValues(alpha: .14),
        Colors.green.shade700,
      ),
    };
    return Container(
      key: ValueKey('inbox-status-$id'),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        inboxOrganizeStatusLabel(status),
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: fg),
      ),
    );
  }

  /// 当前筛选桶为空时的上下文空态：说明该状态的含义，并给出能继续推进的主操作。
  Widget _buildInboxBucketEmpty(
    Map<InboxOrganizeStatus, List<Map<String, dynamic>>> buckets,
    InboxOrganizeStatus filter,
  ) {
    final pendingCount = buckets[InboxOrganizeStatus.pending]!.length;
    final processingCount = buckets[InboxOrganizeStatus.processing]!.length;
    final doneCount = buckets[InboxOrganizeStatus.done]!.length;
    String title = '待整理已清空';
    String message = '';
    String actionLabel = '记入收集箱';
    VoidCallback action = _addInboxDialog;
    InboxOrganizeStatus? secondary;
    switch (filter) {
      case InboxOrganizeStatus.pending:
        title = '待整理已清空';
        message = processingCount > 0
            ? '开始整理的内容都在「处理中」，完成后才会进入「已处理」'
            : '收集箱里的条目都已处理完，可以继续记下新的想法';
        actionLabel = '记入收集箱';
        action = _addInboxDialog;
        secondary = processingCount > 0
            ? InboxOrganizeStatus.processing
            : (doneCount > 0 ? InboxOrganizeStatus.done : null);
      case InboxOrganizeStatus.processing:
        title = '没有处理中的条目';
        message = '打开「带入记账 / 解析行程」或选择「开始整理」后，条目会留在这里直到完成';
        if (pendingCount > 0) {
          actionLabel = '看看待整理';
          action = () =>
              setState(() => _inboxFilter = InboxOrganizeStatus.pending);
          secondary = null;
        } else {
          actionLabel = '记入收集箱';
          action = _addInboxDialog;
          secondary = doneCount > 0 ? InboxOrganizeStatus.done : null;
        }
      case InboxOrganizeStatus.done:
        title = '还没有已处理的条目';
        message = '转待办、转目标或标记已处理后会出现在这里';
        if (pendingCount > 0) {
          actionLabel = '看看待整理';
          action = () =>
              setState(() => _inboxFilter = InboxOrganizeStatus.pending);
        } else if (processingCount > 0) {
          actionLabel = '看看处理中';
          action = () =>
              setState(() => _inboxFilter = InboxOrganizeStatus.processing);
        } else {
          actionLabel = '记入收集箱';
          action = _addInboxDialog;
        }
        secondary = null;
    }
    final icon = filter == InboxOrganizeStatus.done
        ? Icons.task_alt_outlined
        : (filter == InboxOrganizeStatus.processing
              ? Icons.autorenew
              : Icons.inbox_outlined);
    final other = secondary;
    return Column(
      key: ValueKey('inbox-filter-empty-${kInboxOrganizeStatusValues[filter]}'),
      children: [
        AppEmptyState(
          icon: icon,
          title: title,
          message: message,
          actionLabel: actionLabel,
          actionKey: const ValueKey('inbox-filter-empty-action'),
          onAction: action,
        ),
        if (other != null)
          TextButton(
            key: const ValueKey('inbox-filter-empty-secondary'),
            onPressed: () => setState(() => _inboxFilter = other),
            child: Text(
              '看看${inboxOrganizeStatusLabel(other)} ${buckets[other]!.length}',
            ),
          ),
      ],
    );
  }

  Widget _buildInbox(AppState s) {
    if (s.inbox.isEmpty) {
      // v1.9 O4：统一空态（图标 + 主文案 + 说明 + 主按钮），去掉「点右下角 +」冗余提示。
      return ListView(
        key: const Key('inbox-list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(0, 4, 0, _listBottomPadding()),
        children: [
          InboxLinks(s, _addInboxDialog),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: AttentionStrip(s),
          ),
          AppEmptyState(
            key: const ValueKey('inbox-empty'),
            icon: Icons.inbox_outlined,
            title: '收集箱还是空的',
            message: '把想记的文字、链接或图片存在这里，稍后再整理',
            actionLabel: '记入收集箱',
            actionKey: const ValueKey('inbox-empty-add'),
            onAction: _addInboxDialog,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Material(
              borderRadius: BorderRadius.circular(18),
              color: Theme.of(context).colorScheme.surfaceContainerLow,
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.task_alt_outlined),
                    title: const Text('查看待办清单'),
                    subtitle: Text(
                      '未完成 ${s.todos.where((t) => t['is_completed'] != 1 && t['is_completed'] != true).length} 项',
                    ),
                    contentPadding: const EdgeInsets.fromLTRB(16, 0, 76, 0),
                    onTap: () => setState(() {
                      _tab = 0;
                      _todoDate = null;
                      _todoFilter = 'open';
                    }),
                  ),
                  ListTile(
                    leading: const Icon(Icons.flag_outlined),
                    title: const Text('管理个人目标'),
                    subtitle: Text(
                      s.goals.isEmpty ? '从目标模板开始' : '共 ${s.goals.length} 个目标',
                    ),
                    contentPadding: const EdgeInsets.fromLTRB(16, 0, 76, 0),
                    onTap: () => setState(() => _tab = 2),
                  ),
                  ListTile(
                    leading: const Icon(Icons.fact_check_outlined),
                    title: const Text('核对支付通知'),
                    subtitle: Text('待核对 ${s.pendingReviewCount} 笔'),
                    contentPadding: const EdgeInsets.fromLTRB(16, 0, 76, 0),
                    onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                        builder: (_) => ReconcilePage(state: s),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }
    final cs = Theme.of(context).colorScheme;
    final buckets = partitionInboxItems(s.inbox);
    final filter = _resolveInboxFilter(s, buckets);
    final visible = buckets[filter]!;
    final hasStrip = s.pendingReviewCount + pickupCount(s) > 0;
    return Column(
      children: [
        InboxLinks(s, _addInboxDialog),
        _buildInboxFilterBar(buckets, filter),
        Expanded(
          child: ListView.builder(
            key: const Key('inbox-list'),
            controller: _inboxScrollCtrl,
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.fromLTRB(0, 4, 0, _listBottomPadding()),
            itemCount:
                visible.length + (hasStrip ? 1 : 0) + (visible.isEmpty ? 1 : 0),
            itemBuilder: (_, index) {
              if (index == 0 && hasStrip)
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: AttentionStrip(s),
                );
              final i = index - (hasStrip ? 1 : 0);
              if (visible.isEmpty && i == 0) {
                return _buildInboxBucketEmpty(buckets, filter);
              }
              final item = visible[i];
              final id = item['id'].toString();
              final busy = _inboxBusy.contains(id);
              final status = inboxOrganizeStatusOf(item);
              final processed = status == InboxOrganizeStatus.done;
              final imgUrl = (item['image_url'] ?? '').toString();
              final linkUrl = (item['url'] ?? '').toString();
              final content = (item['content'] ?? '').toString();
              final timeLabel = formatInboxTime(item['created_at']);
              final compactBtnStyle = TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              );
              return _withHighlight(
                id,
                Card(
                  key: ValueKey('inbox-item-$id'),
                  margin: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 5,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 8, 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Icon(
                                processed
                                    ? Icons.check_circle_outline
                                    : (status == InboxOrganizeStatus.processing
                                          ? Icons.autorenew
                                          : (imgUrl.isNotEmpty
                                                ? Icons.image_outlined
                                                : (linkUrl.isNotEmpty
                                                      ? Icons.link
                                                      : Icons.notes_outlined))),
                                size: 18,
                                color: processed
                                    ? Colors.green
                                    : (status == InboxOrganizeStatus.processing
                                          ? Colors.orange
                                          : cs.primary),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                content,
                                softWrap: true,
                                style: TextStyle(
                                  fontSize: 14.5,
                                  decoration: processed
                                      ? TextDecoration.lineThrough
                                      : null,
                                  color: processed ? Colors.grey : null,
                                ),
                              ),
                            ),
                            if (!processed && content.trim().isNotEmpty)
                              PopupMenuButton<String>(
                                tooltip: '带入记账或解析行程',
                                enabled: !busy,
                                icon: const Icon(
                                  Icons.ios_share_outlined,
                                  size: 19,
                                ),
                                itemBuilder: (_) => const [
                                  PopupMenuItem(
                                    value: 'ledger',
                                    child: Text('带入记账'),
                                  ),
                                  PopupMenuItem(
                                    value: 'trip',
                                    child: Text('解析行程'),
                                  ),
                                ],
                                onSelected: (key) async {
                                  // 开始带入即进入「处理中」：先持久化（仅待整理→处理中，绝不降级已处理），再打开预填界面。
                                  if (inboxOrganizeStatusOf(item) ==
                                      InboxOrganizeStatus.pending) {
                                    await _runInboxAction(
                                      id,
                                      () => s.beginInboxHandling(item),
                                      '已移至处理中',
                                    );
                                    if (!mounted) return;
                                  }
                                  if (key == 'ledger') {
                                    _addTransactionDialog(
                                      initialNote: content,
                                      initialCategory: '其他',
                                    );
                                  } else {
                                    Navigator.push(
                                      context,
                                      MaterialPageRoute<void>(
                                        builder: (_) => TripImportPage(
                                          state: s,
                                          initialText: content,
                                        ),
                                      ),
                                    );
                                  }
                                },
                              ),
                            PopupMenuButton<String>(
                              key: ValueKey('inbox-more-$id'),
                              tooltip: '整理状态',
                              enabled: !busy,
                              icon: const Icon(Icons.more_horiz, size: 20),
                              itemBuilder: (_) => [
                                if (status ==
                                    InboxOrganizeStatus.pending) ...const <
                                  PopupMenuItem<String>
                                >[
                                  PopupMenuItem(
                                    value: 'start',
                                    child: Text('开始整理'),
                                  ),
                                  PopupMenuItem(
                                    value: 'done',
                                    child: Text('标记已处理'),
                                  ),
                                ] else if (status ==
                                    InboxOrganizeStatus.processing) ...const <
                                  PopupMenuItem<String>
                                >[
                                  PopupMenuItem(
                                    value: 'done',
                                    child: Text('完成整理'),
                                  ),
                                  PopupMenuItem(
                                    value: 'reopen',
                                    child: Text('放回待整理'),
                                  ),
                                ] else ...const <PopupMenuItem<String>>[
                                  PopupMenuItem(
                                    value: 'reopen',
                                    child: Text('重新整理'),
                                  ),
                                ],
                              ],
                              onSelected: (action) {
                                if (action == 'start') {
                                  _runInboxAction(
                                    id,
                                    () => s.setInboxOrganizeStatus(
                                      item,
                                      InboxOrganizeStatus.processing,
                                    ),
                                    '已移至处理中',
                                  );
                                } else if (action == 'done') {
                                  _runInboxAction(
                                    id,
                                    () => s.setInboxOrganizeStatus(
                                      item,
                                      InboxOrganizeStatus.done,
                                    ),
                                    '已标记为已处理',
                                  );
                                } else if (action == 'reopen') {
                                  _runInboxAction(
                                    id,
                                    () => s.setInboxOrganizeStatus(
                                      item,
                                      InboxOrganizeStatus.pending,
                                    ),
                                    '已放回待整理',
                                  );
                                }
                              },
                            ),
                            IconButton(
                              tooltip: '删除',
                              icon: const Icon(Icons.delete_outline, size: 20),
                              onPressed: busy
                                  ? null
                                  : () => _runInboxAction(
                                      id,
                                      () => s.deleteItem('inbox', id),
                                      '已删除',
                                    ),
                            ),
                          ],
                        ),
                        if (linkUrl.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: ActionChip(
                              avatar: Icon(
                                Icons.open_in_new,
                                size: 15,
                                color: cs.primary,
                              ),
                              tooltip: linkUrl,
                              label: Text(
                                linkUrl,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.primary,
                                ),
                              ),
                              visualDensity: VisualDensity.compact,
                              onPressed: () async {
                                final u = Uri.tryParse(linkUrl);
                                if (u != null && await canLaunchUrl(u)) {
                                  await launchUrl(
                                    u,
                                    mode: LaunchMode.externalApplication,
                                  );
                                }
                              },
                            ),
                          ),
                        if (imgUrl.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: GestureDetector(
                              onTap: () => showDialog(
                                context: context,
                                builder: (_) => Dialog(
                                  insetPadding: const EdgeInsets.all(12),
                                  child: InteractiveViewer(
                                    child: Image.network(
                                      s.client.fullUrl(imgUrl),
                                      headers: s.client.authHeaders,
                                      fit: BoxFit.contain,
                                    ),
                                  ),
                                ),
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: Image.network(
                                  s.client.fullUrl(imgUrl),
                                  headers: s.client.authHeaders,
                                  height: 150,
                                  width: double.infinity,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, _, _) =>
                                      const Text('[图片加载失败]'),
                                ),
                              ),
                            ),
                          ),
                        // 窄屏/大字体下时间、状态徽标与操作按钮各自可换行，
                        // 不再把「转待办/转目标」挤出卡片。
                        Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          runSpacing: 4,
                          children: [
                            Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 6,
                              runSpacing: 2,
                              children: [
                                Text(
                                  timeLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Colors.grey,
                                  ),
                                ),
                                _inboxStatusBadge(status, id),
                              ],
                            ),
                            Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 0,
                              children: [
                                if (!processed) ...[
                                  TextButton(
                                    style: compactBtnStyle,
                                    onPressed: busy
                                        ? null
                                        : () => _runInboxAction(
                                            id,
                                            () => s.convertInboxToTodo(item),
                                            '已转为待办',
                                          ),
                                    child: const Text('转待办'),
                                  ),
                                  TextButton(
                                    style: compactBtnStyle,
                                    onPressed: busy
                                        ? null
                                        : () => _runInboxAction(
                                            id,
                                            () => s.convertInboxToGoal(item),
                                            '已转为目标',
                                          ),
                                    child: const Text('转目标'),
                                  ),
                                ],
                                if (busy)
                                  const Padding(
                                    padding: EdgeInsets.only(left: 6),
                                    child: SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// 按发生时间倒序排列（时间靠前/最新在最上方；同时间按创建时间、ID 倒序稳定排序）。
int _compareTxDesc(Map<String, dynamic> a, Map<String, dynamic> b) {
  final ta =
      parseLedgerTimestamp(a['occurred_at']) ??
      parseLedgerTimestamp(a['created_at']);
  final tb =
      parseLedgerTimestamp(b['occurred_at']) ??
      parseLedgerTimestamp(b['created_at']);
  if (ta != null && tb != null) {
    final cmp = tb.compareTo(ta);
    if (cmp != 0) return cmp;
  } else if (tb != null) {
    return 1;
  } else if (ta != null) {
    return -1;
  }
  final ca = (a['created_at'] ?? '').toString();
  final cb = (b['created_at'] ?? '').toString();
  final cCmp = cb.compareTo(ca);
  if (cCmp != 0) return cCmp;
  return (b['id'] ?? '').toString().compareTo((a['id'] ?? '').toString());
}

/// 退款识别：本轮后端 transactions.type 只允许 expense/income，退款先映射为
/// income + category '退款'；未来后端开放 type 'refund' 时同样识别，统一按退款展示。
bool _isRefundTx(Map<String, dynamic> tx) =>
    tx['type'] == 'refund' ||
    (tx['type'] == 'income' && tx['category']?.toString() == '退款');

/// 正向入账（收入或退款）：金额前显示 '+'，用收入同款绿色；其余按支出展示。
bool _isPositiveTx(Map<String, dynamic> tx) =>
    tx['type'] == 'income' || tx['type'] == 'refund';

/// v2.2 P1：记账搜索匹配（备注 / 分类 / 对方 / 金额，大小写不敏感；空查询视为匹配）。
bool ledgerTransactionMatchesQuery(Map<String, dynamic> tx, String rawQuery) {
  final q = rawQuery.trim().toLowerCase();
  if (q.isEmpty) return true;
  if (q.startsWith('¥') || q.startsWith('￥')) {
    final stripped = q.substring(1).trim();
    if (stripped.isEmpty) return true;
    return _ledgerAmountTexts(tx).any((e) => e.contains(stripped));
  }
  final fields = <String>[
    (tx['note'] ?? '').toString(),
    (tx['category'] ?? '').toString(),
    (tx['counterparty'] ?? '').toString(),
    (tx['merchant'] ?? '').toString(),
  ];
  if (fields.any((f) => f.toLowerCase().contains(q))) return true;
  return _ledgerAmountTexts(tx).any((e) => e.contains(q));
}

List<String> _ledgerAmountTexts(Map<String, dynamic> tx) {
  final amt = (tx['amount'] as num?)?.toDouble() ?? 0;
  final fixed = amt.toStringAsFixed(2);
  return <String>[
    fixed,
    formatMoney(amt),
    amt == amt.roundToDouble() ? amt.round().toString() : fixed,
  ];
}

// -----------------------------------------------------------------------------
// 1.5.0 outbox：顶部待同步胶囊 + 失败重试 bottom sheet（只读 outbox / 调 flushOutbox）
// -----------------------------------------------------------------------------

const String _kOutboxBadgeKey = 'action-outbox-badge';

String _outboxOpLabel(String op) {
  switch (op) {
    case 'delete':
      return '删除';
    case 'upsert':
      return '保存';
    default:
      return op;
  }
}

String _outboxErrorText(Object e) {
  final s = e.toString().trim();
  if (s.startsWith('Exception: ')) {
    final rest = s.substring('Exception: '.length).trim();
    return rest.isEmpty ? '未知错误' : rest;
  }
  return s.isEmpty ? '未知错误' : s;
}

/// AppBar 里的 outbox 状态胶囊：`pendingCount + failedCount > 0` 才出现，
/// 失败（failedCount > 0）用主题的警示色（errorContainer/onErrorContainer）。
class _OutboxBadge extends StatelessWidget {
  const _OutboxBadge({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state.outbox,
      builder: (context, _) {
        final outbox = state.outbox;
        final pending = outbox.pendingCount;
        final failed = outbox.failedCount;
        final total = pending + failed;
        if (total <= 0) return const SizedBox.shrink();
        final cs = Theme.of(context).colorScheme;
        final danger = failed > 0;
        final bg = danger ? cs.errorContainer : cs.secondaryContainer;
        final fg = danger ? cs.onErrorContainer : cs.onSecondaryContainer;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
          child: Material(
            color: bg,
            borderRadius: BorderRadius.circular(999),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const ValueKey(_kOutboxBadgeKey),
              borderRadius: BorderRadius.circular(999),
              onTap: () => _showOutboxSheet(context, state),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      danger ? Icons.sync_problem : Icons.cloud_upload_outlined,
                      size: 14,
                      color: fg,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '待同步 $total',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: fg,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

Future<void> _showOutboxSheet(BuildContext context, AppState state) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _OutboxSheet(state: state),
  );
}

/// 待同步队列 bottom sheet：逐条显示 resource/op/attempts/lastError，
/// 右上角「重试」统一调用 `state.flushOutbox()`。
class _OutboxSheet extends StatefulWidget {
  const _OutboxSheet({required this.state});

  final AppState state;

  @override
  State<_OutboxSheet> createState() => _OutboxSheetState();
}

class _OutboxSheetState extends State<_OutboxSheet> {
  bool _busy = false;
  String? _hint;

  Future<void> _retry() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _hint = null;
    });
    String? err;
    try {
      // r-cli 契约：Future<void> flushOutbox()（手动重试入口）。
      await widget.state.flushOutbox();
    } catch (e) {
      err = _outboxErrorText(e);
    }
    if (!mounted) return;
    final outbox = widget.state.outbox;
    final left = outbox.pendingCount + outbox.failedCount;
    setState(() {
      _busy = false;
      if (err != null) {
        _hint = '重试失败：$err';
      } else if (left <= 0) {
        _hint = '已全部同步';
      } else {
        _hint = '重试完成：仍有 $left 条待同步（失败 ${outbox.failedCount} 条）';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final cs = Theme.of(context).colorScheme;
    final maxHeight = MediaQuery.of(context).size.height * 0.7;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: ListenableBuilder(
          listenable: s.outbox,
          builder: (context, _) {
            final outbox = s.outbox;
            final entries = outbox.entries;
            final pending = outbox.pendingCount;
            final failed = outbox.failedCount;
            final total = pending + failed;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '待同步 $total',
                              style: Theme.of(context).textTheme.titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '待同步 $pending 条 · 失败 $failed 条',
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        key: const ValueKey('outbox-retry'),
                        onPressed: _busy || total <= 0 ? null : _retry,
                        icon: _busy
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh, size: 18),
                        label: Text(_busy ? '重试中…' : '重试'),
                      ),
                    ],
                  ),
                ),
                if (_hint != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text(
                      _hint!,
                      key: const ValueKey('outbox-retry-hint'),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                if (entries.isEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
                    child: Text(
                      '没有待同步的修改',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  )
                else
                  Flexible(
                    child: ListView.separated(
                      key: const ValueKey('outbox-list'),
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                      itemCount: entries.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (context, index) =>
                          _buildEntryCard(context, entries[index]),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildEntryCard(BuildContext context, OutboxEntry e) {
    final cs = Theme.of(context).colorScheme;
    final failed = e.status == 'failed';
    final isDelete = e.op == 'delete';
    final fg = failed ? cs.error : cs.primary;
    final bg = failed ? cs.errorContainer : cs.secondaryContainer;
    final onBg = failed ? cs.onErrorContainer : cs.onSecondaryContainer;
    final lastError = (e.lastError ?? '').trim();
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: failed ? cs.error.withValues(alpha: 0.45) : cs.outlineVariant,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              isDelete ? Icons.delete_outline : Icons.edit_outlined,
              size: 18,
              color: fg,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${recycleResourceLabel(e.resource)} · ${_outboxOpLabel(e.op)}',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${e.resource} · ${e.op} · 尝试 ${e.attempts} 次',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                if (lastError.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    '最近错误：$lastError',
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.35,
                      color: failed ? cs.error : cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              failed ? '失败' : '待同步',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: onBg,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// AA 分摊编辑行草稿（action_page 私有；只在记账弹窗存活期间使用）。
class _AaDraftRow {
  _AaDraftRow({String name = '', String amount = ''})
    : nameCtrl = TextEditingController(text: name),
      amountCtrl = TextEditingController(text: amount);

  final TextEditingController nameCtrl;
  final TextEditingController amountCtrl;
}

/// 疑似重复组的稳定 key（成员 id 原始顺序拼接；组已是时间升序）。
String _duplicateGroupKey(List<Map<String, dynamic>> group) =>
    group.map((t) => t['id']?.toString() ?? '').join('|');

/// 交易来源的中文标签（与后端 source 取值一一对应）。
String _ledgerSourceLabel(String? source) {
  switch (source) {
    case 'manual':
      return '手动';
    case 'auto_notification':
      return '通知';
    case 'recurring':
      return '周期账';
    case 'import':
      return '导入';
    default:
      return (source == null || source.isEmpty) ? '手动' : source;
  }
}

/// 本地时间 `yyyy-MM-dd HH:mm`（用于疑似重复确认面板）。
String _formatLocalDateTime(DateTime local) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
}

/// 金额回填文本框用：整数不带小数，其余保留两位。
String _plainAmount(double value) {
  if (value == value.roundToDouble()) return value.toStringAsFixed(0);
  return value.toStringAsFixed(2);
}
