import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../utils/ledger_search_query.dart';
import '../utils/period.dart' show parseLedgerTimestamp;

/// 日期页返回结果：mode ∈ month / day / custom / all；anchor 为月或日的锚点，range 为自定义区间（含首尾自然日）。
class LedgerDateSelection {
  const LedgerDateSelection({
    required this.mode,
    required this.anchor,
    this.range,
  });

  final String mode;
  final DateTime anchor;
  final DateTimeRange? range;
}

/// 独立「选择月份与日期」页：快捷周期、年度 12 个月宫格（带服务端月度预聚合支出）、自定义起止日期。
class LedgerDatePage extends StatefulWidget {
  const LedgerDatePage({
    super.key,
    required this.state,
    this.initialAnchor,
    this.scope = 'all',
    this.initialMode = 'month',
    this.initialRange,
  });

  final String scope;
  final AppState state;
  final DateTime? initialAnchor;
  final String initialMode;
  final DateTimeRange? initialRange;

  @override
  State<LedgerDatePage> createState() => _LedgerDatePageState();
}

class _LedgerDatePageState extends State<LedgerDatePage> {
  late int _year;
  late DateTime _selectedAnchor;
  DateTimeRange? _pickedRange;
  bool _loadingMonths = true;
  Map<int, double> _monthExpense = {};

  @override
  void initState() {
    super.initState();
    _selectedAnchor = widget.initialAnchor ?? DateTime.now();
    _year = _selectedAnchor.year;
    _pickedRange = widget.initialRange;
    _loadYearSummary();
  }

  void _shift(int step) {
    final a = _selectedAnchor;
    switch (widget.initialMode) {
      case 'day':
        _popQuick('day', DateTime(a.year, a.month, a.day + step));
      case 'week':
        _popQuick('week', DateTime(a.year, a.month, a.day + step * 7));
      case 'custom':
        final range = _pickedRange;
        if (range == null) return;
        final delta = Duration(
          days: (range.end.difference(range.start).inDays + 1) * step,
        );
        _popQuick(
          'custom',
          range.start.add(delta),
          DateTimeRange(
            start: range.start.add(delta),
            end: range.end.add(delta),
          ),
        );
      case 'all':
        return;
      default:
        _popQuick('month', DateTime(a.year, a.month + step));
    }
  }

  Future<void> _loadYearSummary() async {
    final local = _computeLocalMonthExpense(_year);
    setState(() {
      _monthExpense = local;
      _loadingMonths = widget.state.isConfigured;
    });
    if (!widget.state.isConfigured) return;
    try {
      final res = await widget.state.client.getLedgerSummary(
        year: _year,
        scope: widget.scope,
      );
      final monthly = (res['monthly'] as List? ?? const []);
      final map = <int, double>{};
      for (final m in monthly) {
        if (m is! Map) continue;
        final key = (m['month'] ?? '').toString();
        final parts = key.split('-');
        if (parts.length != 2) continue;
        final mm = int.tryParse(parts[1]);
        if (mm != null && mm >= 1 && mm <= 12) {
          map[mm] = (m['expense'] as num?)?.toDouble() ?? 0;
        }
      }
      if (!mounted || _year != (res['year'] as num?)?.toInt()) return;
      setState(() {
        if (map.isNotEmpty) _monthExpense = {...local, ...map};
        _loadingMonths = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingMonths = false);
    }
  }

  Map<int, double> _computeLocalMonthExpense(int year) {
    final out = <int, double>{};
    for (final tx in widget.state.transactions) {
      if (tx['confirm_status'] == 'pending' ||
          !ledgerTxMatchesScope(tx, widget.scope))
        continue;
      if (tx['type'] == 'income') continue;
      final at = parseLedgerTimestamp(tx['occurred_at'])?.toLocal();
      if (at == null || at.year != year) continue;
      out[at.month] =
          (out[at.month] ?? 0) + ((tx['amount'] as num?)?.toDouble() ?? 0);
    }
    return out;
  }

  void _popQuick(String mode, DateTime anchor, [DateTimeRange? range]) {
    Navigator.pop(
      context,
      LedgerDateSelection(mode: mode, anchor: anchor, range: range),
    );
  }

  Future<void> _pickCustomRange() async {
    final now = DateTime.now();
    final initial =
        _pickedRange ??
        DateTimeRange(
          start: DateTime(
            now.year,
            now.month,
            now.day,
          ).subtract(const Duration(days: 6)),
          end: DateTime(now.year, now.month, now.day),
        );
    final picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2018, 1, 1),
      lastDate: DateTime(now.year + 2, 12, 31),
      initialDateRange: initial,
      helpText: '选择自定义日期区间',
      saveText: '应用',
    );
    if (picked == null || !mounted) return;
    setState(() {
      _pickedRange = DateTimeRange(
        start: DateTime(
          picked.start.year,
          picked.start.month,
          picked.start.day,
        ),
        end: DateTime(picked.end.year, picked.end.month, picked.end.day),
      );
    });
  }

  String _fmtRange(DateTimeRange r) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(r.start.month)}/${two(r.start.day)}–${two(r.end.month)}/${two(r.end.day)}';
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);
    final thisMonthStart = DateTime(now.year, now.month, 1);
    final lastMonthStart = DateTime(now.year, now.month - 1, 1);
    return Scaffold(
      backgroundColor: const Color(0xFFF5F6FA),
      appBar: AppBar(
        backgroundColor: Colors.white,
        foregroundColor: const Color(0xFF171A22),
        elevation: 0,
        scrolledUnderElevation: 0,
        title: const Text(
          '选择月份与日期',
          style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 28),
        children: [
          // 快捷周期
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFFEBEDF2)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '快捷周期',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF171A22),
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _quickChip('今天', () => _popQuick('day', todayStart)),
                    _quickChip('本周', () => _popQuick('week', todayStart)),
                    _quickChip('前一周期', () => _shift(-1)),
                    _quickChip('后一周期', () => _shift(1)),
                    _quickChip('本月', () => _popQuick('month', thisMonthStart)),
                    _quickChip('上月', () => _popQuick('month', lastMonthStart)),
                    _quickChip(
                      '近 7 天',
                      () => _popQuick(
                        'custom',
                        todayStart,
                        DateTimeRange(
                          start: todayStart.subtract(const Duration(days: 6)),
                          end: todayStart,
                        ),
                      ),
                    ),
                    _quickChip(
                      '近 30 天',
                      () => _popQuick(
                        'custom',
                        todayStart,
                        DateTimeRange(
                          start: todayStart.subtract(const Duration(days: 29)),
                          end: todayStart,
                        ),
                      ),
                    ),
                    _quickChip(
                      '全年汇总',
                      () => _popQuick(
                        'custom',
                        DateTime(now.year, 1, 1),
                        DateTimeRange(
                          start: DateTime(now.year, 1, 1),
                          end: DateTime(now.year, 12, 31),
                        ),
                      ),
                    ),
                    _quickChip('全部历史', () => _popQuick('all', todayStart)),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          // 年度 12 个月宫格
          Container(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFFEBEDF2)),
            ),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    IconButton(
                      key: const ValueKey('ledger_date_prev_year'),
                      onPressed: () {
                        setState(() => _year--);
                        _loadYearSummary();
                      },
                      icon: const Icon(Icons.chevron_left_rounded),
                    ),
                    Text(
                      '$_year 年',
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF171A22),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('ledger_date_next_year'),
                      onPressed: () {
                        setState(() => _year++);
                        _loadYearSummary();
                      },
                      icon: const Icon(Icons.chevron_right_rounded),
                    ),
                  ],
                ),
                if (_loadingMonths)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 6),
                    child: LinearProgressIndicator(minHeight: 2),
                  ),
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3,
                    crossAxisSpacing: 10,
                    mainAxisSpacing: 10,
                    childAspectRatio: 1.55,
                  ),
                  itemCount: 12,
                  itemBuilder: (_, i) {
                    final month = i + 1;
                    final exp = _monthExpense[month] ?? 0;
                    final selected =
                        widget.initialMode == 'month' &&
                        _selectedAnchor.year == _year &&
                        _selectedAnchor.month == month;
                    return InkWell(
                      key: ValueKey('ledger_date_month_$month'),
                      borderRadius: BorderRadius.circular(12),
                      onTap: () =>
                          _popQuick('month', DateTime(_year, month, 1)),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: selected
                              ? const Color(0xFFE8EEFC)
                              : const Color(0xFFF5F6FA),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: selected
                                ? const Color(0xFF2563EB)
                                : Colors.transparent,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              '$month月',
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: selected
                                    ? const Color(0xFF1D4ED8)
                                    : const Color(0xFF171A22),
                              ),
                            ),
                            Text(
                              exp > 0 ? '¥${exp.toStringAsFixed(0)}' : '¥0',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                color: Color(0xFF6B7280),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          // 自定义日期区间
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFFEBEDF2)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  '自定义日期区间',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF171A22),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  _pickedRange != null
                      ? '已选 ${_fmtRange(_pickedRange!)}（共 ${_pickedRange!.end.difference(_pickedRange!.start).inDays + 1} 天）'
                      : '适合发薪周期、单次出游或季度对账',
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: Color(0xFF6B7280),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        key: const ValueKey('ledger_date_pick_range'),
                        onPressed: _pickCustomRange,
                        icon: const Icon(Icons.date_range_rounded, size: 18),
                        label: const Text('选择起止日期', maxLines: 1),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        key: const ValueKey('ledger_date_apply_range'),
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFF2563EB),
                        ),
                        onPressed: _pickedRange == null
                            ? null
                            : () => _popQuick(
                                'custom',
                                _pickedRange!.start,
                                _pickedRange,
                              ),
                        child: Text(
                          _pickedRange != null
                              ? '应用 ${_fmtRange(_pickedRange!)}'
                              : '应用区间',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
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
    );
  }

  Widget _quickChip(String label, VoidCallback onTap) {
    return ActionChip(
      label: Text(label, maxLines: 1, style: const TextStyle(fontSize: 12.5)),
      onPressed: onTap,
      backgroundColor: const Color(0xFFF5F6FA),
      side: const BorderSide(color: Color(0xFFEBEDF2)),
      labelStyle: const TextStyle(color: Color(0xFF1D4ED8)),
    );
  }
}
