// LifeOS v1.8 财务闭环 · 报销 / 垫付 / 核销 界面（App 端）。
//
// 页面：
//   - [ReimbursementsPage]       列表：汇总（待报销应收总额 + 各状态笔数）、状态筛选、下拉刷新、空态/错误重试、
//                                新建报销（[ReimbursementFormPage]）。
//   - [ReimbursementDetailPage]  详情：全部字段、来源交易摘要、到账记录、编辑 / 删除 / 记到账 / 核销剩余。
//
// 约定：
//   - 服务端所有金额都是「分」的整数；本文件的输入解析（[parseYuanToCents]）与展示（[formatCents]）负责 元↔分。
//   - 错误统一走 [financeErrorText]（优先服务端 message，缺省按 code 映射中文），不向用户抛异常/崩溃。
//   - 所有可交互控件带稳定的 ValueKey（reimb_* 前缀），便于 widget 测试；清单见 docs/v18/finance-app.md。
import 'dart:async';

// 与项目其余页面保持一致使用 flutter/material；Flutter 3.50 的迁移提示不影响构建。
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/finance_service.dart';
import '../theme/tokens.dart';

/* -------------------------------------------------------------------------- */
/*                              纯函数：格式化 / 校验                           */
/* -------------------------------------------------------------------------- */

/// 分 → 元展示，例：12345 → `¥123.45`，-50 → `-¥0.50`。
String formatCents(int cents) {
  final neg = cents < 0;
  final abs = cents.abs();
  final whole = abs ~/ 100;
  final frac = (abs % 100).toString().padLeft(2, '0');
  final digits = whole.toString();
  final buf = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buf.write(',');
    buf.write(digits[i]);
  }
  return '${neg ? '-' : ''}¥$buf.$frac';
}

/// 元 → `¥x.xx` 展示（服务端派生字段 / 交易 amount 为元时用）。
String formatYuan(double yuan) => formatCents((yuan * 100).round());

/// 分 → 可编辑金额文本（无货币符号），例：12345 → `123.45`。
String centsToInput(int cents) => (cents / 100).toStringAsFixed(2);

/// DateTime → `YYYY-MM-DD`。
String formatYmd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 严格解析 `YYYY-MM-DD`（拒绝 2026-02-30 之类不存在的日期），失败返回 null。
DateTime? parseYmd(String? raw) {
  final s = (raw ?? '').trim();
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(s);
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  if (y < 1 || mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  final dt = DateTime(y, mo, d);
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return dt;
}

/// 金额输入解析结果：[cents] 与 [error] 二选一。
class MoneyParseResult {
  final int? cents;
  final String? error;
  const MoneyParseResult.ok(this.cents) : error = null;
  const MoneyParseResult.error(this.error) : cents = null;
  bool get ok => cents != null;
}

/// 把用户输入的「元」转成「分」。规则：
///   - 必填、只能是十进制数字（可带小数），不允许负号 / 科学计数 / 千分位逗号；
///   - 最多两位小数；转换用 `(double * 100).round()`（避免 123.45 * 100 = 12344.999… 的浮点误差）；
///   - 结果必须 > 0 且 ≤ [kMaxReimbursementCents]（1e11 分 = 10 亿元）。
MoneyParseResult parseYuanToCents(String raw, {bool allowZero = false}) {
  final s = raw.trim();
  if (s.isEmpty) return const MoneyParseResult.error('请输入金额');
  if (s.startsWith('-')) return const MoneyParseResult.error('金额必须大于 0');
  if (!RegExp(r'^[0-9]+(\.[0-9]+)?$').hasMatch(s)) {
    return const MoneyParseResult.error('金额格式不正确，请输入数字（如 12.50）');
  }
  final dot = s.indexOf('.');
  if (dot >= 0 && s.length - dot - 1 > 2) {
    return const MoneyParseResult.error('金额最多保留两位小数');
  }
  final value = double.tryParse(s);
  if (value == null || !value.isFinite) {
    return const MoneyParseResult.error('金额格式不正确，请输入数字（如 12.50）');
  }
  if (value > kMaxReimbursementCents / 100) {
    return const MoneyParseResult.error('金额超出上限（最多 10 亿元）');
  }
  final cents = (value * 100).round();
  if (cents > kMaxReimbursementCents) {
    return const MoneyParseResult.error('金额超出上限（最多 10 亿元）');
  }
  if (cents == 0) {
    return allowZero ? const MoneyParseResult.ok(0) : const MoneyParseResult.error('金额必须大于 0');
  }
  return MoneyParseResult.ok(cents);
}

/// 报销单状态中文标签。
String reimbStatusLabel(String status) {
  switch (status) {
    case 'open':
      return '待报销';
    case 'partial':
      return '部分到账';
    case 'settled':
      return '已结清';
    case 'written_off':
      return '已核销';
  }
  return status;
}

Color reimbStatusColor(String status, ColorScheme cs) {
  switch (status) {
    case 'open':
      return cs.primary;
    case 'partial':
      return kMist;
    case 'settled':
      return kSuccess;
    case 'written_off':
      return cs.onSurfaceVariant;
  }
  return cs.outline;
}

/// 到期日（YYYY-MM-DD）是否已逾期：仅待报销/部分到账的未结清单据，且到期日早于今天（本地日历日）。
bool isReimbOverdue(Reimbursement r, {DateTime? now}) {
  if (!r.isActive) return false;
  final due = parseYmd(r.dueDate);
  if (due == null) return false;
  final n = now ?? DateTime.now();
  final today = DateTime(n.year, n.month, n.day);
  return due.isBefore(today);
}

double _numOf(dynamic v) => v is num ? v.toDouble() : double.tryParse(v?.toString() ?? '') ?? 0.0;

/// ISO 时间 → 本地 `YYYY-MM-DD`；无法解析时原样返回。
String formatIsoDate(String? iso) {
  if (iso == null || iso.trim().isEmpty) return '';
  final d = DateTime.tryParse(iso);
  if (d == null) return iso;
  return formatYmd(d.toLocal());
}

/// ISO 时间 → 本地 `YYYY-MM-DD HH:mm`。
String formatIsoDateTime(String? iso) {
  if (iso == null || iso.trim().isEmpty) return '';
  final d = DateTime.tryParse(iso);
  if (d == null) return iso;
  final l = d.toLocal();
  final hh = l.hour.toString().padLeft(2, '0');
  final mm = l.minute.toString().padLeft(2, '0');
  return '${formatYmd(l)} $hh:$mm';
}

String _txIdOf(Map<String, dynamic> tx) => (tx['id'] ?? '').toString().trim();

String _txCategoryOf(Map<String, dynamic> tx) {
  final cat = (tx['category'] ?? '').toString().trim();
  if (cat.isNotEmpty) return cat;
  final kind = (tx['kind'] ?? '').toString().trim();
  return kind.isEmpty ? '未分类' : kind;
}

/// 交易下拉展示文案：`分类 · ¥金额 · 日期`（如 `交通 · ¥88.00 · 2026-11-02`）。
String reimburseTxnLabel(Map<String, dynamic> tx) {
  final cat = _txCategoryOf(tx);
  final amount = formatCents((_numOf(tx['amount']) * 100).round());
  final date = formatIsoDate(tx['occurred_at']?.toString());
  return '$cat · $amount${date.isEmpty ? '' : ' · $date'}';
}

/// 可关联为报销来源的垫付交易：本人（owner_id == 当前成员）+ 已确认（confirm_status == confirmed）+ 支出。
List<Map<String, dynamic>> eligibleReimburseExpenseTxns(AppState state) {
  final me = (state.currentMember?['id'] ?? '').toString().trim();
  final out = <Map<String, dynamic>>[];
  for (final tx in state.transactions) {
    if (tx['deleted_at'] != null) continue;
    if ((tx['confirm_status'] ?? '').toString() != 'confirmed') continue;
    if ((tx['type'] ?? '').toString() != 'expense') continue;
    final owner = (tx['owner_id'] ?? '').toString().trim();
    if (me.isNotEmpty) {
      if (owner != me) continue;
    } else if (owner.isNotEmpty) {
      continue;
    }
    final id = _txIdOf(tx);
    if (id.isEmpty) continue;
    if (_numOf(tx['amount']) <= 0) continue;
    out.add(tx);
  }
  return out;
}

/// 可关联为到账交易的收入：本人 + 已确认 + 收入。
List<Map<String, dynamic>> eligibleReimburseIncomeTxns(AppState state) {
  final me = (state.currentMember?['id'] ?? '').toString().trim();
  final out = <Map<String, dynamic>>[];
  for (final tx in state.transactions) {
    if (tx['deleted_at'] != null) continue;
    if ((tx['confirm_status'] ?? '').toString() != 'confirmed') continue;
    if ((tx['type'] ?? '').toString() != 'income') continue;
    final owner = (tx['owner_id'] ?? '').toString().trim();
    if (me.isNotEmpty) {
      if (owner != me) continue;
    } else if (owner.isNotEmpty) {
      continue;
    }
    final id = _txIdOf(tx);
    if (id.isEmpty) continue;
    if (_numOf(tx['amount']) <= 0) continue;
    out.add(tx);
  }
  return out;
}

String _txLabelForIncome(AppState state, Map<String, dynamic> tx) {
  final cat = _txCategoryOf(tx);
  final amount = formatCents((_numOf(tx['amount']) * 100).round());
  final date = formatIsoDate(tx['occurred_at']?.toString());
  return '收入 · $cat · $amount${date.isEmpty ? '' : ' · $date'}';
}

/* -------------------------------------------------------------------------- */
/*                                  列表页                                     */
/* -------------------------------------------------------------------------- */

/// 报销 / 垫付列表页。
class ReimbursementsPage extends StatefulWidget {
  const ReimbursementsPage({
    super.key,
    required this.state,
    this.service,
  });

  final AppState state;

  /// 可注入的 service（测试用 fake http / fake service）；缺省用 [FinanceService.fromState]。
  final FinanceService? service;

  @override
  State<ReimbursementsPage> createState() => _ReimbursementsPageState();
}

class _ReimbursementsPageState extends State<ReimbursementsPage> {
  FinanceService? _service;
  String _status = 'all';
  ReimbursementListResult? _result;
  ReimbursementSummary _summary = ReimbursementSummary.empty;
  bool _loading = false;
  String? _error;
  int _seq = 0;

  FinanceService get _svc => _service ??= widget.service ?? FinanceService.fromState(widget.state);

  @override
  void initState() {
    super.initState();
    unawaited(_load(clear: true));
  }

  Future<void> _load({bool clear = false}) async {
    final seq = ++_seq;
    if (!mounted) return;
    setState(() {
      _loading = true;
      if (clear) {
        _result = null;
        _error = null;
      }
    });
    try {
      final res = await _svc.list(status: _status);
      if (!mounted || seq != _seq) return;
      setState(() {
        _result = res;
        _summary = res.summary;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      final msg = financeErrorText(e, fallback: '加载失败，请稍后重试');
      final hadData = _result != null;
      setState(() {
        _loading = false;
        // 已有数据时保留旧列表，同时在列表顶部展示内联错误横幅 + 重试。
        _error = msg;
      });
      if (hadData) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('刷新失败：$msg')));
      }
    }
  }

  Future<void> _refresh() => _load();

  void _onStatusChanged(String value) {
    if (_status == value) return;
    setState(() => _status = value);
    unawaited(_load(clear: true));
  }

  Future<void> _openCreate() async {
    final created = await Navigator.of(context).push<Reimbursement>(
      MaterialPageRoute(
        builder: (_) => ReimbursementFormPage(state: widget.state, service: _svc),
      ),
    );
    if (!mounted || created == null) return;
    // 新建的单据必为「待报销」；当前筛选看不到它时自动切回全部。
    if (_status == 'settled' || _status == 'written_off') {
      setState(() => _status = 'all');
      await _load(clear: true);
    } else {
      await _load();
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已新建报销单「${created.title}」')),
    );
  }

  Future<void> _openDetail(Reimbursement item) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => ReimbursementDetailPage(
          initial: item,
          state: widget.state,
          service: _svc,
          onChanged: () {
            if (mounted) unawaited(_load());
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: kPageBackgroundOf(cs),
      appBar: AppBar(
        title: const Text('报销 / 垫付'),
        backgroundColor: kPageBackgroundOf(cs),
        surfaceTintColor: Colors.transparent,
      ),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('reimb_add'),
        onPressed: _openCreate,
        icon: const Icon(Icons.add),
        label: const Text('新建报销'),
      ),
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _refresh,
          child: ListView(
            key: const Key('reimb_list'),
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(kGapPage, kGapPage, kGapPage, 112),
            children: [
              _buildSummary(cs),
              const SizedBox(height: kGapPage),
              _buildFilterBar(cs),
              const SizedBox(height: kGapPage),
              ..._buildContent(cs),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSummary(ColorScheme cs) {
    return Container(
      key: const Key('reimb_summary'),
      padding: const EdgeInsets.all(kPadCard),
      decoration: BoxDecoration(
        color: kCardColorOf(cs),
        borderRadius: BorderRadius.circular(kRadiusCard),
        boxShadow: kCardShadowOf(cs),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '待报销应收总额',
                      style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      formatCents(_summary.receivableTotalCents),
                      key: const Key('reimb_receivable_total'),
                      style: kAmountStyle.copyWith(
                        fontSize: 28,
                        fontWeight: FontWeight.w700,
                        color: cs.onSurface,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '别人还欠你的钱（到账 + 核销前）',
                      style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant, fontSize: 11),
                    ),
                  ],
                ),
              ),
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.request_quote_outlined, color: cs.primary, size: 22),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Divider(height: 1, color: kDividerOf(cs)),
          const SizedBox(height: 12),
          Row(
            children: [
              _summaryCount(cs, '全部', _summary.all, const Key('reimb_count_all')),
              _summaryCount(cs, '待报销', _summary.pendingCount, const Key('reimb_count_pending')),
              _summaryCount(cs, '已结清', _summary.settled, const Key('reimb_count_settled')),
              _summaryCount(cs, '已核销', _summary.writtenOff, const Key('reimb_count_written_off')),
            ],
          ),
        ],
      ),
    );
  }

  Widget _summaryCount(ColorScheme cs, String label, int count, Key key) {
    return Expanded(
      child: Column(
        children: [
          Text(
            '$count',
            key: key,
            style: kTitleStyle.copyWith(
              fontSize: 17,
              fontWeight: FontWeight.w700,
              color: cs.onSurface,
              fontFeatures: kTabularFigures,
            ),
          ),
          const SizedBox(height: 2),
          Text(label, style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }

  Widget _buildFilterBar(ColorScheme cs) {
    final filters = <(String, String)>[
      ('all', '全部'),
      ('open', '待报销'),
      ('settled', '已结清'),
      ('written_off', '已核销'),
    ];
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (var i = 0; i < filters.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            ChoiceChip(
              key: Key('reimb_status_${filters[i].$1}'),
              label: Text(filters[i].$2),
              selected: _status == filters[i].$1,
              showCheckmark: false,
              labelStyle: TextStyle(
                fontSize: 13,
                fontWeight: _status == filters[i].$1 ? FontWeight.w600 : FontWeight.w500,
                color: _status == filters[i].$1 ? cs.onPrimary : cs.onSurface,
              ),
              selectedColor: cs.primary,
              backgroundColor: kCardColorOf(cs),
              side: BorderSide(color: _status == filters[i].$1 ? cs.primary : kDividerOf(cs)),
              onSelected: (_) => _onStatusChanged(filters[i].$1),
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _buildContent(ColorScheme cs) {
    final res = _result;
    if (res == null && _loading) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 48),
          child: Center(
            child: CircularProgressIndicator(key: const Key('reimb_loading')),
          ),
        ),
      ];
    }
    if (res == null) {
      return [
        _ErrorState(
          message: _error ?? '加载失败，请稍后重试',
          onRetry: _loading ? null : () => unawaited(_load(clear: true)),
        ),
      ];
    }
    final items = res.items;
    return [
      if (_error != null) _InlineErrorBanner(message: _error!, onRetry: () => unawaited(_load())),
      if (items.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 44, horizontal: 24),
          child: Column(
            children: [
              Icon(Icons.receipt_long_outlined, size: 52, color: cs.onSurfaceVariant.withValues(alpha: 0.6)),
              const SizedBox(height: 12),
              Text(
                '还没有报销单',
                key: const Key('reimb_empty'),
                style: kTitleStyle.copyWith(fontSize: 16, fontWeight: FontWeight.w600, color: cs.onSurface),
              ),
              const SizedBox(height: 6),
              Text(
                _status == 'all'
                    ? '垫付后点右下角「新建报销」，到账后记得来记一笔'
                    : '当前筛选下没有报销单，试试切换到其他状态',
                textAlign: TextAlign.center,
                style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
              ),
            ],
          ),
        )
      else
        for (final item in items) ...[
          _ReimbursementCard(item: item, onTap: () => _openDetail(item)),
          const SizedBox(height: kGapItem),
        ],
    ];
  }
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.message, this.onRetry});
  final String message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 24),
      child: Column(
        children: [
          Icon(Icons.cloud_off_outlined, size: 48, color: cs.onSurfaceVariant.withValues(alpha: 0.7)),
          const SizedBox(height: 12),
          Text(
            '加载失败',
            style: kTitleStyle.copyWith(fontSize: 16, fontWeight: FontWeight.w600, color: cs.onSurface),
          ),
          const SizedBox(height: 6),
          Text(
            message,
            key: const Key('reimb_error'),
            textAlign: TextAlign.center,
            style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 14),
          FilledButton.tonalIcon(
            key: const Key('reimb_retry'),
            onPressed: onRetry,
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('重试'),
          ),
        ],
      ),
    );
  }
}

class _InlineErrorBanner extends StatelessWidget {
  const _InlineErrorBanner({required this.message, required this.onRetry});
  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: kGapItem),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: cs.error.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(kRadiusControl),
        border: Border.all(color: cs.error.withValues(alpha: 0.25)),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 18, color: cs.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              key: const Key('reimb_error'),
              style: kCaptionStyle.copyWith(color: cs.error),
            ),
          ),
          TextButton(
            key: const Key('reimb_retry'),
            onPressed: onRetry,
            child: const Text('重试'),
          ),
        ],
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({super.key, required this.status});
  final String status;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = reimbStatusColor(status, cs);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        reimbStatusLabel(status),
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: color),
      ),
    );
  }
}

class _ReimbursementCard extends StatelessWidget {
  const _ReimbursementCard({required this.item, required this.onTap});
  final Reimbursement item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final overdue = isReimbOverdue(item);
    final percent = (item.progress * 100).round();
    final remainingColor = item.remainingCents > 0 ? cs.primary : cs.onSurfaceVariant;
    final note = item.note?.trim() ?? '';
    return Material(
      color: kCardColorOf(cs),
      borderRadius: BorderRadius.circular(kRadiusCard),
      shadowColor: Colors.transparent,
      child: InkWell(
        key: ValueKey('reimb_item_${item.id}'),
        borderRadius: BorderRadius.circular(kRadiusCard),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(kPadCard),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(kRadiusCard),
            border: Border.all(color: kDividerOf(cs)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      item.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: kTitleStyle.copyWith(fontSize: 16, fontWeight: FontWeight.w600, color: cs.onSurface),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _StatusBadge(key: ValueKey('reimb_badge_${item.id}'), status: item.status),
                ],
              ),
              if ((item.counterparty ?? '').trim().isNotEmpty) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    Icon(Icons.business_outlined, size: 14, color: cs.onSurfaceVariant),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        item.counterparty!.trim(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 10),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('剩余应收', style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant)),
                        const SizedBox(height: 2),
                        Text(
                          formatCents(item.remainingCents),
                          key: ValueKey('reimb_remaining_${item.id}'),
                          style: kAmountStyle.copyWith(
                            fontSize: 24,
                            fontWeight: FontWeight.w700,
                            color: remainingColor,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        '已到账 ${formatCents(item.settledAmountCents)}',
                        key: ValueKey('reimb_settled_${item.id}'),
                        style: kCaptionStyle.copyWith(color: kSuccess, fontWeight: FontWeight.w600),
                      ),
                      if (item.writtenOffCents > 0)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            '已核销 ${formatCents(item.writtenOffCents)}',
                            key: ValueKey('reimb_written_off_${item.id}'),
                            style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: item.progress,
                  minHeight: 6,
                  backgroundColor: kMutedSurfaceOf(cs),
                  valueColor: AlwaysStoppedAnimation<Color>(
                    item.isWrittenOff ? cs.onSurfaceVariant : cs.primary,
                  ),
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '预计 ${formatCents(item.expectedAmountCents)} · 到账/核销进度 $percent%',
                style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant, fontSize: 11),
              ),
              if (item.dueDate != null && item.dueDate!.trim().isNotEmpty) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(Icons.event_outlined, size: 14, color: overdue ? kDanger : cs.onSurfaceVariant),
                    const SizedBox(width: 4),
                    Text(
                      '到期 ${item.dueDate}',
                      key: ValueKey('reimb_due_${item.id}'),
                      style: kCaptionStyle.copyWith(
                        color: overdue ? kDanger : cs.onSurfaceVariant,
                        fontWeight: overdue ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                    if (overdue) ...[
                      const SizedBox(width: 6),
                      Container(
                        key: ValueKey('reimb_overdue_${item.id}'),
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                        decoration: BoxDecoration(
                          color: kDanger.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Text(
                          '已逾期',
                          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: kDanger),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
              if (note.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  note,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/* -------------------------------------------------------------------------- */
/*                              通用小组件                                      */
/* -------------------------------------------------------------------------- */

class _SectionCard extends StatelessWidget {
  const _SectionCard({super.key, required this.title, required this.child, this.titleTrailing});
  final String title;
  final Widget child;
  final Widget? titleTrailing;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: kGapItem),
      padding: const EdgeInsets.all(kPadCard),
      decoration: BoxDecoration(
        color: kCardColorOf(cs),
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: kDividerOf(cs)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: kSectionTitleStyle.copyWith(fontSize: 14, fontWeight: FontWeight.w600, color: cs.onSurface),
                ),
              ),
              ?titleTrailing,
            ],
          ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({super.key, required this.label, required this.value, this.valueKey, this.valueColor});
  final String label;
  final String value;
  final Key? valueKey;
  final Color? valueColor;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(label, style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant)),
          ),
          Expanded(
            child: SelectableText(
              value,
              key: valueKey,
              style: kBodyStyle.copyWith(fontSize: 13, color: valueColor ?? cs.onSurface),
            ),
          ),
        ],
      ),
    );
  }
}

/* -------------------------------------------------------------------------- */
/*                                  表单页                                     */
/* -------------------------------------------------------------------------- */

/// 新建 / 编辑报销单表单页。`existing == null` 为新建；否则为编辑。
class ReimbursementFormPage extends StatefulWidget {
  const ReimbursementFormPage({
    super.key,
    required this.state,
    this.service,
    this.existing,
  });

  final AppState state;
  final FinanceService? service;
  final Reimbursement? existing;

  @override
  State<ReimbursementFormPage> createState() => _ReimbursementFormPageState();
}

class _ReimbursementFormPageState extends State<ReimbursementFormPage> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _amountCtrl;
  late final TextEditingController _counterpartyCtrl;
  late final TextEditingController _noteCtrl;
  FinanceService? _service;
  String? _dueDate;
  String _sourceTxnId = '';
  String? _titleError;
  String? _amountError;
  String? _submitError;
  bool _submitting = false;

  FinanceService get _svc => _service ??= widget.service ?? FinanceService.fromState(widget.state);

  bool get _isEdit => widget.existing != null;
  bool get _amountLocked => widget.existing?.isAmountLocked ?? false;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _titleCtrl = TextEditingController(text: e?.title ?? '');
    _amountCtrl = TextEditingController(text: e == null ? '' : centsToInput(e.expectedAmountCents));
    _counterpartyCtrl = TextEditingController(text: e?.counterparty ?? '');
    _noteCtrl = TextEditingController(text: e?.note ?? '');
    _dueDate = e?.dueDate;
    _sourceTxnId = '';
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _amountCtrl.dispose();
    _counterpartyCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickDueDate() async {
    final now = DateTime.now();
    final initial = parseYmd(_dueDate) ?? now;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000, 1, 1),
      lastDate: DateTime(2100, 12, 31),
      helpText: '选择到期日',
    );
    if (picked != null && mounted) {
      setState(() => _dueDate = formatYmd(picked));
    }
  }

  Future<void> _submit() async {
    if (_submitting) return;
    FocusScope.of(context).unfocus();
    final title = _titleCtrl.text.trim();
    String? titleErr;
    if (title.isEmpty) {
      titleErr = '请填写报销标题';
    } else if (title.length > 200) {
      titleErr = '标题最多 200 个字符';
    }
    final money = parseYuanToCents(_amountCtrl.text);
    final String? amountErr = money.ok ? null : money.error;
    String? submitErr;
    if ((_counterpartyCtrl.text.trim()).length > 120) submitErr = '对方 / 单位最多 120 个字符';
    if (_noteCtrl.text.trim().length > 2000) submitErr = '备注最多 2000 个字符';
    setState(() {
      _titleError = titleErr;
      _amountError = amountErr;
      _submitError = submitErr;
    });
    // 本地校验不通过：不发请求。
    if (titleErr != null || amountErr != null || submitErr != null) return;

    final existing = widget.existing;
    setState(() => _submitting = true);
    try {
      final Reimbursement saved;
      if (existing == null) {
        saved = await _svc.create(
          title: title,
          expectedAmountCents: money.cents!,
          counterparty: _counterpartyCtrl.text.trim().isEmpty ? null : _counterpartyCtrl.text.trim(),
          dueDate: _dueDate,
          note: _noteCtrl.text.trim().isEmpty ? null : _noteCtrl.text.trim(),
          sourceTxnId: _sourceTxnId.isEmpty ? null : _sourceTxnId,
        );
      } else {
        saved = await _svc.update(
          existing.id,
          title: title,
          // 已发生到账/核销时预计金额只读，不随请求提交（服务端也会 409 拦截）。
          expectedAmountCents: _amountLocked ? null : money.cents,
          counterparty: _counterpartyCtrl.text.trim(),
          dueDate: _dueDate ?? '',
          note: _noteCtrl.text.trim(),
        );
      }
      if (!mounted) return;
      Navigator.of(context).pop(saved);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = financeErrorText(e, fallback: '保存失败，请稍后重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final txns = eligibleReimburseExpenseTxns(widget.state);
    final existing = widget.existing;
    return Scaffold(
      backgroundColor: kPageBackgroundOf(cs),
      appBar: AppBar(
        title: Text(_isEdit ? '编辑报销' : '新建报销'),
        backgroundColor: kPageBackgroundOf(cs),
        surfaceTintColor: Colors.transparent,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            if (_amountLocked)
              Container(
                key: const Key('reimb_form_amount_locked_hint'),
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(kRadiusControl),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.lock_outline, size: 18, color: cs.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '已发生到账或核销：预计金额不可修改，仍可修改标题、对方、到期日与备注。',
                        key: const Key('reimb_edit_locked_hint'),
                        style: kCaptionStyle.copyWith(color: cs.onSurface),
                      ),
                    ),
                  ],
                ),
              ),
            TextField(
              key: const Key('reimb_form_title'),
              controller: _titleCtrl,
              enabled: !_submitting,
              maxLength: 200,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(
                labelText: '标题 *',
                hintText: '例如：差旅垫付 / 团建餐费',
                counterText: '',
              ),
              onChanged: (_) {
                if (_titleError != null) setState(() => _titleError = null);
              },
            ),
            if (_titleError != null)
              Padding(
                key: const Key('reimb_form_title_error'),
                padding: const EdgeInsets.only(left: 12, top: 6),
                child: Text(_titleError!, style: TextStyle(fontSize: 12, color: cs.error)),
              ),
            const SizedBox(height: 14),
            TextField(
              key: const Key('reimb_form_amount'),
              controller: _amountCtrl,
              enabled: !_submitting,
              readOnly: _amountLocked,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(
                labelText: '预计可报销金额（元）*',
                prefixText: '¥ ',
                helperText: _amountLocked ? '已发生到账或核销，金额只读' : '最多两位小数，例如 123.45',
                suffixIcon: _amountLocked ? const Icon(Icons.lock_outline, size: 18) : null,
              ),
              onChanged: (_) {
                if (_amountError != null) setState(() => _amountError = null);
              },
            ),
            if (_amountError != null)
              Padding(
                key: const Key('reimb_form_amount_error'),
                padding: const EdgeInsets.only(left: 12, top: 6),
                child: Text(_amountError!, style: TextStyle(fontSize: 12, color: cs.error)),
              ),
            const SizedBox(height: 14),
            TextField(
              key: const Key('reimb_form_counterparty'),
              controller: _counterpartyCtrl,
              enabled: !_submitting,
              maxLength: 120,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(
                labelText: '对方 / 单位（选填）',
                hintText: '例如：公司 / 张三',
                counterText: '',
              ),
            ),
            const SizedBox(height: 14),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: InkWell(
                    key: const Key('reimb_form_due_date'),
                    borderRadius: BorderRadius.circular(kRadiusControl),
                    onTap: _submitting ? null : _pickDueDate,
                    child: InputDecorator(
                      isEmpty: _dueDate == null,
                      decoration: const InputDecoration(
                        labelText: '到期日（选填）',
                        prefixIcon: Icon(Icons.event_outlined),
                        suffixIcon: Icon(Icons.expand_more, size: 18),
                      ),
                      child: Text(
                        _dueDate ?? '选择到期日',
                        style: TextStyle(
                          fontSize: 14,
                          color: _dueDate == null ? cs.onSurfaceVariant : cs.onSurface,
                        ),
                      ),
                    ),
                  ),
                ),
                if (_dueDate != null)
                  IconButton(
                    key: const Key('reimb_form_due_clear'),
                    tooltip: '清除到期日',
                    onPressed: _submitting ? null : () => setState(() => _dueDate = null),
                    icon: const Icon(Icons.close, size: 18),
                  ),
              ],
            ),
            const SizedBox(height: 14),
            TextField(
              key: const Key('reimb_form_note'),
              controller: _noteCtrl,
              enabled: !_submitting,
              minLines: 2,
              maxLines: 4,
              decoration: const InputDecoration(
                labelText: '备注（选填）',
                hintText: '补充说明，如：发票已交财务',
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 14),
            if (!_isEdit) ...[
              InputDecorator(
                isEmpty: _sourceTxnId.isEmpty,
                decoration: InputDecoration(
                  labelText: '关联垫付交易（选填）',
                  helperText: txns.isEmpty
                      ? '暂无可关联的本人已确认支出交易'
                      : '仅显示本人已确认的支出交易，选中后自动带入金额',
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    key: const Key('reimb_form_source_txn'),
                    value: _sourceTxnId,
                    isExpanded: true,
                    isDense: true,
                    focusColor: Colors.transparent,
                    menuMaxHeight: 320,
                    items: [
                      const DropdownMenuItem<String>(
                        value: '',
                        child: Text('不关联垫付交易', overflow: TextOverflow.ellipsis),
                      ),
                      for (final tx in txns)
                        DropdownMenuItem<String>(
                          value: _txIdOf(tx),
                          child: Text(reimburseTxnLabel(tx), overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: _submitting
                        ? null
                        : (v) {
                            final next = v ?? '';
                            setState(() {
                              _sourceTxnId = next;
                              if (next.isNotEmpty && _amountCtrl.text.trim().isEmpty) {
                                for (final tx in txns) {
                                  if (_txIdOf(tx) == next) {
                                    final cents = (_numOf(tx['amount']) * 100).round();
                                    if (cents > 0) _amountCtrl.text = centsToInput(cents);
                                    break;
                                  }
                                }
                              }
                            });
                          },
                  ),
                ),
              ),
            ] else if ((existing?.sourceTxnId ?? '').isNotEmpty) ...[
              _InfoRow(
                key: const Key('reimb_form_source_readonly'),
                label: '关联垫付',
                value: existing!.sourceTxnId!,
              ),
            ],
            if (_submitError != null) ...[
              const SizedBox(height: 14),
              Container(
                key: const Key('reimb_form_error'),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cs.error.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(kRadiusControl),
                  border: Border.all(color: cs.error.withValues(alpha: 0.25)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline, size: 18, color: cs.error),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(_submitError!, style: TextStyle(fontSize: 13, color: cs.error)),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 20),
            SizedBox(
              height: 48,
              child: FilledButton.icon(
                key: const Key('reimb_form_submit'),
                onPressed: _submitting ? null : _submit,
                icon: _submitting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.check),
                label: Text(_isEdit ? '保存修改' : '提交报销单'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/* -------------------------------------------------------------------------- */
/*                                  详情页                                     */
/* -------------------------------------------------------------------------- */

/// 报销单详情页：全部字段 + 来源交易摘要 + 到账记录 + 操作（编辑 / 删除 / 记到账 / 核销剩余）。
class ReimbursementDetailPage extends StatefulWidget {
  const ReimbursementDetailPage({
    super.key,
    required this.initial,
    required this.state,
    this.service,
    this.onChanged,
  });

  final Reimbursement initial;
  final AppState state;
  final FinanceService? service;

  /// 任何成功的写操作后回调（列表页据此刷新）。
  final VoidCallback? onChanged;

  @override
  State<ReimbursementDetailPage> createState() => _ReimbursementDetailPageState();
}

class _ReimbursementDetailPageState extends State<ReimbursementDetailPage> {
  FinanceService? _service;
  late Reimbursement _item;
  bool _busy = false;
  String? _pageError;

  FinanceService get _svc => _service ??= widget.service ?? FinanceService.fromState(widget.state);

  @override
  void initState() {
    super.initState();
    _item = widget.initial;
  }

  bool get _canAct => !_busy && _item.isActive && _item.remainingCents > 0;

  void _showError(String msg) {
    if (!mounted) return;
    setState(() => _pageError = msg);
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text(msg)));
  }

  void _applyUpdated(Reimbursement updated, {String? snack}) {
    if (!mounted) return;
    setState(() {
      _item = updated;
      _pageError = null;
      _busy = false;
    });
    widget.onChanged?.call();
    if (snack != null) {
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(SnackBar(content: Text(snack)));
    }
  }

  Future<void> _reload() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final fresh = await _svc.get(_item.id);
      if (!mounted) return;
      setState(() {
        _item = fresh;
        _pageError = null;
        _busy = false;
      });
      widget.onChanged?.call();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _showError(financeErrorText(e, fallback: '刷新失败，请稍后重试'));
    }
  }

  Future<void> _openEdit() async {
    if (_busy) return;
    final saved = await Navigator.of(context).push<Reimbursement>(
      MaterialPageRoute(
        builder: (_) => ReimbursementFormPage(
          state: widget.state,
          service: _svc,
          existing: _item,
        ),
      ),
    );
    if (!mounted || saved == null) return;
    _applyUpdated(saved, snack: '已保存修改');
  }

  Future<void> _openSettle() async {
    if (!_canAct) return;
    final before = _item;
    final updated = await showModalBottomSheet<Reimbursement>(
      context: context,
      isScrollControlled: true,
      backgroundColor: kCardColorOf(Theme.of(context).colorScheme),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
      ),
      builder: (_) => _SettleSheet(state: widget.state, service: _svc, item: before),
    );
    if (!mounted || updated == null) return;
    final delta = updated.settledAmountCents - before.settledAmountCents;
    _applyUpdated(updated, snack: '已记录到账 ${formatCents(delta)}');
  }

  Future<void> _confirmDelete() async {
    if (_busy) return;
    final ok = await _showConfirmDialog(
      context,
      title: '删除报销单',
      contentKey: const Key('reimb_delete_message'),
      content: const Text('删除后这张报销单不再计入应收与消费口径，且不可恢复。\n已到账的报销单不能删除，可改为核销剩余。'),
      confirmLabel: '确认删除',
      confirmKey: const Key('reimb_confirm_ok'),
      cancelKey: const Key('reimb_confirm_cancel'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    try {
      await _svc.remove(_item.id);
      if (!mounted) return;
      widget.onChanged?.call();
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(const SnackBar(content: Text('已删除报销单')));
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _showError(financeErrorText(e, fallback: '删除失败，请稍后重试'));
    }
  }

  Future<void> _confirmWriteOff() async {
    if (!_canAct) return;
    final cs = Theme.of(context).colorScheme;
    final remainingText = formatCents(_item.remainingCents);
    final ok = await _showConfirmDialog(
      context,
      title: '核销剩余',
      contentKey: const Key('reimb_writeoff_message'),
      content: Text(
        '核销后，剩余 $remainingText 将转为你个人承担（不再计入待报销应收，也不可撤销）。',
        style: TextStyle(color: cs.onSurface),
      ),
      confirmLabel: '确认核销',
      confirmKey: const Key('reimb_writeoff_confirm'),
      cancelKey: const Key('reimb_writeoff_cancel'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busy = true);
    try {
      final updated = await _svc.writeOff(_item.id);
      _applyUpdated(updated, snack: '已核销剩余 $remainingText，转为个人承担');
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _showError(financeErrorText(e, fallback: '核销失败，请稍后重试'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final r = _item;
    final overdue = isReimbOverdue(r);
    final note = r.note?.trim() ?? '';
    final counterparty = r.counterparty?.trim() ?? '';
    return Scaffold(
      backgroundColor: kPageBackgroundOf(cs),
      appBar: AppBar(
        title: const Text('报销详情'),
        backgroundColor: kPageBackgroundOf(cs),
        surfaceTintColor: Colors.transparent,
        actions: [
          IconButton(
            key: const Key('reimb_detail_refresh'),
            tooltip: '刷新',
            onPressed: _busy ? null : _reload,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          key: const Key('reimb_detail_list'),
          padding: const EdgeInsets.fromLTRB(kGapPage, kGapPage, kGapPage, 32),
          children: [
            _buildHero(cs, r, overdue),
            const SizedBox(height: kGapItem),
            if (_pageError != null)
              Container(
                key: const Key('reimb_detail_error_banner'),
                margin: const EdgeInsets.only(bottom: kGapItem),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cs.error.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(kRadiusControl),
                  border: Border.all(color: cs.error.withValues(alpha: 0.25)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline, size: 18, color: cs.error),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _pageError!,
                        key: const Key('reimb_detail_error'),
                        style: TextStyle(fontSize: 13, color: cs.error),
                      ),
                    ),
                    TextButton(
                      onPressed: _busy ? null : _reload,
                      child: const Text('刷新'),
                    ),
                  ],
                ),
              ),
            _buildActions(cs, r),
            const SizedBox(height: kGapItem),
            _SectionCard(
              key: const Key('reimb_detail_info'),
              title: '报销信息',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _InfoRow(label: '对方 / 单位', value: counterparty.isEmpty ? '未填写' : counterparty, valueKey: const Key('reimb_detail_counterparty')),
                  _InfoRow(
                    label: '到期日',
                    value: r.dueDate == null || r.dueDate!.isEmpty ? '未设置' : '${r.dueDate}${overdue ? '（已逾期）' : ''}',
                    valueKey: const Key('reimb_detail_due'),
                    valueColor: overdue ? kDanger : null,
                  ),
                  _InfoRow(label: '状态', value: reimbStatusLabel(r.status), valueKey: const Key('reimb_detail_status')),
                  _InfoRow(label: '备注', value: note.isEmpty ? '无' : note, valueKey: const Key('reimb_detail_note')),
                  _InfoRow(
                    label: '附件',
                    value: r.attachmentUrl == null || r.attachmentUrl!.isEmpty ? '无' : r.attachmentUrl!,
                    valueKey: const Key('reimb_detail_attachment'),
                  ),
                  _InfoRow(label: '创建时间', value: formatIsoDateTime(r.createdAt), valueKey: const Key('reimb_detail_created_at')),
                  _InfoRow(label: '最近更新', value: formatIsoDateTime(r.updatedAt), valueKey: const Key('reimb_detail_updated_at')),
                  _InfoRow(label: '单号', value: r.id, valueKey: const Key('reimb_detail_id')),
                ],
              ),
            ),
            _buildSourceSection(cs, r),
            _buildSettlementsSection(cs, r),
          ],
        ),
      ),
    );
  }

  Widget _buildHero(ColorScheme cs, Reimbursement r, bool overdue) {
    final remainingColor = r.remainingCents > 0 ? cs.primary : cs.onSurfaceVariant;
    final percent = (r.progress * 100).round();
    return Container(
      padding: const EdgeInsets.all(kPadCard),
      decoration: BoxDecoration(
        color: kCardColorOf(cs),
        borderRadius: BorderRadius.circular(kRadiusCard),
        boxShadow: kCardShadowOf(cs),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  r.title,
                  key: const Key('reimb_detail_title'),
                  style: kTitleStyle.copyWith(fontSize: 19, fontWeight: FontWeight.w700, color: cs.onSurface),
                ),
              ),
              const SizedBox(width: 8),
              _StatusBadge(key: const Key('reimb_detail_badge'), status: r.status),
            ],
          ),
          if ((r.counterparty ?? '').trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(Icons.business_outlined, size: 14, color: cs.onSurfaceVariant),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    r.counterparty!.trim(),
                    style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 14),
          Text('待收剩余', style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant)),
          const SizedBox(height: 2),
          Text(
            formatCents(r.remainingCents),
            key: const Key('reimb_detail_remaining'),
            style: kAmountStyle.copyWith(
              fontSize: 30,
              fontWeight: FontWeight.w700,
              color: remainingColor,
              fontFeatures: kTabularFigures,
            ),
          ),
          if (r.isWrittenOff && r.writtenOffCents > 0)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '剩余应收已全部核销，转为个人承担 ${formatCents(r.writtenOffCents)}',
                style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
              ),
            )
          else if (r.isSettled)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '已全部到账，无需继续跟进',
                style: kCaptionStyle.copyWith(color: kSuccess),
              ),
            ),
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: r.progress,
              minHeight: 8,
              backgroundColor: kMutedSurfaceOf(cs),
              valueColor: AlwaysStoppedAnimation<Color>(r.isWrittenOff ? cs.onSurfaceVariant : cs.primary),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '到账 + 核销进度 $percent%',
            style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant, fontSize: 11),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _MiniStat(label: '预计报销', value: formatCents(r.expectedAmountCents), valueKey: const Key('reimb_detail_expected')),
              ),
              Expanded(
                child: _MiniStat(label: '已到账', value: formatCents(r.settledAmountCents), valueKey: const Key('reimb_detail_settled'), color: kSuccess),
              ),
              Expanded(
                child: _MiniStat(label: '已核销（个人承担）', value: formatCents(r.writtenOffCents), valueKey: const Key('reimb_detail_written_off')),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildActions(ColorScheme cs, Reimbursement r) {
    final active = _canAct;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        FilledButton.icon(
          key: const Key('reimb_settle'),
          onPressed: active ? _openSettle : null,
          icon: const Icon(Icons.payments_outlined, size: 18),
          label: const Text('记到账'),
        ),
        OutlinedButton.icon(
          key: const Key('reimb_writeoff'),
          onPressed: active ? _confirmWriteOff : null,
          icon: const Icon(Icons.assignment_turned_in_outlined, size: 18),
          label: const Text('核销剩余'),
        ),
        OutlinedButton.icon(
          key: const Key('reimb_edit'),
          onPressed: _busy ? null : _openEdit,
          icon: const Icon(Icons.edit_outlined, size: 18),
          label: const Text('编辑'),
        ),
        TextButton.icon(
          key: const Key('reimb_delete'),
          onPressed: _busy ? null : _confirmDelete,
          style: TextButton.styleFrom(foregroundColor: kDanger),
          icon: const Icon(Icons.delete_outline, size: 18),
          label: const Text('删除'),
        ),
      ],
    );
  }

  Widget _buildSourceSection(ColorScheme cs, Reimbursement r) {
    final tx = r.sourceTxn;
    Widget body;
    if (tx != null) {
      final cat = _txCategoryOf(tx);
      final amountCents = (_numOf(tx['amount']) * 100).round();
      final occurred = formatIsoDate(tx['occurred_at']?.toString());
      final cp = (tx['counterparty'] ?? '').toString().trim();
      final note = (tx['note'] ?? '').toString().trim();
      body = Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(color: cs.primary.withValues(alpha: 0.12), shape: BoxShape.circle),
            child: Icon(Icons.receipt_long_outlined, size: 18, color: cs.primary),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        cat,
                        key: const Key('reimb_detail_source_txn'),
                        style: kBodyStyle.copyWith(fontSize: 14, fontWeight: FontWeight.w600, color: cs.onSurface),
                      ),
                    ),
                    Text(
                      formatCents(amountCents),
                      style: kAmountStyle.copyWith(fontWeight: FontWeight.w600, color: cs.onSurface),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '${occurred.isEmpty ? '日期未知' : occurred}${cp.isEmpty ? '' : ' · 对方 $cp'}',
                  style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
                ),
                if (note.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(note, style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant)),
                  ),
              ],
            ),
          ),
        ],
      );
    } else if ((r.sourceTxnId ?? '').isNotEmpty) {
      body = Text(
        '已关联垫付交易：${r.sourceTxnId}（交易明细未返回）',
        key: const Key('reimb_detail_source_txn'),
        style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
      );
    } else {
      body = Text(
        '未关联垫付交易',
        key: const Key('reimb_detail_source_none'),
        style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
      );
    }
    return _SectionCard(
      key: const Key('reimb_detail_source'),
      title: '来源交易摘要',
      child: body,
    );
  }

  Widget _buildSettlementsSection(ColorScheme cs, Reimbursement r) {
    final list = r.settlements;
    return _SectionCard(
      key: const Key('reimb_detail_settlements'),
      title: '到账记录',
      titleTrailing: Text(
        '${list.length} 笔',
        key: const Key('reimb_settlement_count'),
        style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
      ),
      child: list.isEmpty
          ? Text(
              '还没有到账记录',
              key: const Key('reimb_settlements_empty'),
              style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
            )
          : Column(
              children: [
                for (var i = 0; i < list.length; i++) ...[
                  if (i > 0) Divider(height: 16, color: kDividerOf(cs)),
                  _settlementRow(cs, list[i]),
                ],
              ],
            ),
    );
  }

  Widget _settlementRow(ColorScheme cs, ReimbursementSettlement s) {
    String txnText;
    final txnId = s.txnId;
    if (txnId == null || txnId.isEmpty) {
      txnText = '未关联到账交易';
    } else {
      Map<String, dynamic>? found;
      for (final tx in widget.state.transactions) {
        if (_txIdOf(tx) == txnId) {
          found = tx;
          break;
        }
      }
      if (found != null) {
        final cat = _txCategoryOf(found);
        final amount = formatCents((_numOf(found['amount']) * 100).round());
        final date = formatIsoDate(found['occurred_at']?.toString());
        txnText = '关联到账交易：$cat · $amount${date.isEmpty ? '' : ' · $date'}';
      } else {
        txnText = '关联到账交易：$txnId';
      }
    }
    return Row(
      key: ValueKey('reimb_settlement_${s.id}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.check_circle_outline, size: 18, color: kSuccess),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                formatIsoDateTime(s.settledAt),
                style: kBodyStyle.copyWith(fontSize: 13, fontWeight: FontWeight.w500, color: cs.onSurface),
              ),
              const SizedBox(height: 2),
              Text(txnText, style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant)),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Text(
          '+${formatCents(s.amountCents)}',
          style: kAmountStyle.copyWith(fontWeight: FontWeight.w700, color: kSuccess),
        ),
      ],
    );
  }
}

class _MiniStat extends StatelessWidget {
  const _MiniStat({required this.label, required this.value, this.valueKey, this.color});
  final String label;
  final String value;
  final Key? valueKey;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant, fontSize: 11),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          key: valueKey,
          style: kAmountStyle.copyWith(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: color ?? cs.onSurface,
            fontFeatures: kTabularFigures,
          ),
        ),
      ],
    );
  }
}

/// 通用二次确认框；返回 true 表示用户点了确认。
Future<bool> _showConfirmDialog(
  BuildContext context, {
  required String title,
  required Key contentKey,
  required Widget content,
  required String confirmLabel,
  required Key confirmKey,
  required Key cancelKey,
  bool destructive = false,
}) async {
  final cs = Theme.of(context).colorScheme;
  final res = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      return AlertDialog(
        title: Text(title, style: kTitleStyle.copyWith(fontSize: 18, fontWeight: FontWeight.w700)),
        content: SingleChildScrollView(
          child: KeyedSubtree(key: contentKey, child: DefaultTextStyle.merge(style: kBodyStyle.copyWith(fontSize: 14), child: content)),
        ),
        actions: [
          TextButton(
            key: cancelKey,
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: confirmKey,
            style: destructive ? FilledButton.styleFrom(backgroundColor: cs.error, foregroundColor: cs.onError) : null,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(confirmLabel),
          ),
        ],
      );
    },
  );
  return res ?? false;
}

/* -------------------------------------------------------------------------- */
/*                              记到账底部表单                                  */
/* -------------------------------------------------------------------------- */

class _SettleSheet extends StatefulWidget {
  const _SettleSheet({required this.state, required this.service, required this.item});
  final AppState state;
  final FinanceService service;
  final Reimbursement item;

  @override
  State<_SettleSheet> createState() => _SettleSheetState();
}

class _SettleSheetState extends State<_SettleSheet> {
  late final TextEditingController _amountCtrl;
  late final TextEditingController _dateCtrl;
  String _txnId = '';
  String? _amountError;
  String? _dateError;
  String? _submitError;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    // 金额默认剩余全额（元，两位小数）；日期默认今天（可改）。
    _amountCtrl = TextEditingController(text: centsToInput(widget.item.remainingCents));
    _dateCtrl = TextEditingController(text: formatYmd(DateTime.now()));
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _dateCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final initial = parseYmd(_dateCtrl.text) ?? DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000, 1, 1),
      lastDate: DateTime(2100, 12, 31),
      helpText: '选择到账日期',
    );
    if (picked != null && mounted) {
      setState(() {
        _dateCtrl.text = formatYmd(picked);
        _dateError = null;
      });
    }
  }

  Future<void> _submit() async {
    if (_submitting) return;
    FocusScope.of(context).unfocus();
    final money = parseYuanToCents(_amountCtrl.text);
    final date = parseYmd(_dateCtrl.text);
    setState(() {
      _amountError = money.ok ? null : money.error;
      _dateError = date == null ? '日期格式应为 YYYY-MM-DD（如 2026-11-20）' : null;
      _submitError = null;
    });
    if (!money.ok || date == null) return;
    setState(() => _submitting = true);
    try {
      // 以本地中午 12 点转 UTC 发送，避免时区换算把日期挪到前一天/后一天。
      final settledAt = DateTime(date.year, date.month, date.day, 12).toUtc().toIso8601String();
      final updated = await widget.service.settle(
        widget.item.id,
        amountCents: money.cents!,
        txnId: _txnId.isEmpty ? null : _txnId,
        settledAt: settledAt,
      );
      if (!mounted) return;
      Navigator.of(context).pop(updated);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = financeErrorText(e, fallback: '记录到账失败，请稍后重试');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final incomeTxns = eligibleReimburseIncomeTxns(widget.state);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          key: const Key('reimb_settle_sheet'),
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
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
                '记到账',
                style: kTitleStyle.copyWith(fontSize: 18, fontWeight: FontWeight.w700, color: cs.onSurface),
              ),
              const SizedBox(height: 4),
              Text(
                '${widget.item.title} · 剩余应收 ${formatCents(widget.item.remainingCents)}',
                key: const Key('reimb_settle_hint'),
                style: kCaptionStyle.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 14),
              TextField(
                key: const Key('reimb_settle_amount'),
                controller: _amountCtrl,
                enabled: !_submitting,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  labelText: '到账金额（元）',
                  prefixText: '¥ ',
                  helperText: '默认剩余全额，可改为部分到账；超过剩余会被服务端拒绝',
                ),
                onChanged: (_) {
                  if (_amountError != null) setState(() => _amountError = null);
                },
              ),
              if (_amountError != null)
                Padding(
                  key: const Key('reimb_settle_amount_error'),
                  padding: const EdgeInsets.only(left: 12, top: 6),
                  child: Text(_amountError!, style: TextStyle(fontSize: 12, color: cs.error)),
                ),
              const SizedBox(height: 14),
              TextField(
                key: const Key('reimb_settle_date'),
                controller: _dateCtrl,
                enabled: !_submitting,
                keyboardType: TextInputType.datetime,
                decoration: InputDecoration(
                  labelText: '到账日期（YYYY-MM-DD）',
                  prefixIcon: const Icon(Icons.event_outlined),
                  suffixIcon: IconButton(
                    key: const Key('reimb_settle_date_pick'),
                    tooltip: '选择日期',
                    onPressed: _submitting ? null : _pickDate,
                    icon: const Icon(Icons.calendar_month_outlined),
                  ),
                ),
                onChanged: (_) {
                  if (_dateError != null) setState(() => _dateError = null);
                },
              ),
              if (_dateError != null)
                Padding(
                  key: const Key('reimb_settle_date_error'),
                  padding: const EdgeInsets.only(left: 12, top: 6),
                  child: Text(_dateError!, style: TextStyle(fontSize: 12, color: cs.error)),
                ),
              const SizedBox(height: 14),
              InputDecorator(
                isEmpty: _txnId.isEmpty,
                decoration: InputDecoration(
                  labelText: '关联到账交易（选填）',
                  helperText: incomeTxns.isEmpty
                      ? '暂无可关联的本人已确认收入交易，可留空'
                      : '仅显示本人已确认的收入交易，可留空',
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    key: const Key('reimb_settle_txn'),
                    value: _txnId,
                    isExpanded: true,
                    isDense: true,
                    focusColor: Colors.transparent,
                    menuMaxHeight: 320,
                    items: [
                      const DropdownMenuItem<String>(
                        value: '',
                        child: Text('不关联到账交易（留空）', overflow: TextOverflow.ellipsis),
                      ),
                      for (final tx in incomeTxns)
                        DropdownMenuItem<String>(
                          value: _txIdOf(tx),
                          child: Text(_txLabelForIncome(widget.state, tx), overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: _submitting
                        ? null
                        : (v) => setState(() {
                              _txnId = v ?? '';
                              _submitError = null;
                            }),
                  ),
                ),
              ),
              if (_submitError != null) ...[
                const SizedBox(height: 14),
                Container(
                  key: const Key('reimb_settle_error'),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.error.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(kRadiusControl),
                    border: Border.all(color: cs.error.withValues(alpha: 0.25)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.error_outline, size: 18, color: cs.error),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(_submitError!, style: TextStyle(fontSize: 13, color: cs.error)),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 18),
              SizedBox(
                height: 48,
                child: FilledButton.icon(
                  key: const Key('reimb_settle_submit'),
                  onPressed: _submitting ? null : _submit,
                  icon: _submitting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.check),
                  label: Text(_submitting ? '提交中…' : '确认到账'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
