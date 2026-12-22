import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/kitchen_insights.dart';
import '../widgets/common/common.dart';

/// 食材库存智能预警页（v1.6）：纯离线读取 [AppState.pantryItems]，
/// 用 [computeKitchenInsights] 与后端同口径计算到期状态 / 低库存 / 风险分 / 建议采购清单。
/// 「加入购物清单」直接调用 [AppState.addShoppingItem] 乐观写入本地并入 outbox，不依赖网络。
class PantryInsightsPage extends StatefulWidget {
  const PantryInsightsPage({super.key, required this.state, this.today});

  final AppState state;

  /// 仅测试注入：统计日 `YYYY-MM-DD`；为空时取当前北京时间日期（非法值回退当前日期）。
  final String? today;

  @override
  State<PantryInsightsPage> createState() => _PantryInsightsPageState();
}

class _PantryInsightsPageState extends State<PantryInsightsPage> {
  /// 首帧先渲染加载骨架，post-frame 后切换为内容（离线数据同步可用，无网络请求）。
  bool _loading = true;
  bool _refreshing = false;

  /// 本次访问内已加入购物清单的建议（按归一化名称），加入后按钮置为「已加入」。
  final Set<String> _addedKeys = <String>{};

  AppState get _state => widget.state;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _loading = false);
    });
  }

  void _snack(String msg) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg)));
  }

  String _errorText(Object e) {
    final s = e.toString();
    return s.startsWith('Exception: ') ? s.substring('Exception: '.length) : s;
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await _state.syncAll();
      if (!mounted) return;
      final err = _state.lastError;
      if (err != null && err.trim().isNotEmpty) _snack('刷新失败：$err');
    } catch (e) {
      if (!mounted) return;
      _snack('刷新失败：${_errorText(e)}');
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _addSuggestion(Map<String, dynamic> suggestion) async {
    final key = (suggestion['normalized_name'] ?? '').toString();
    final name = (suggestion['name'] ?? '').toString().trim();
    if (key.isEmpty || name.isEmpty) return;
    final qtyText = (suggestion['qty_text'] ?? '').toString().trim();
    try {
      // 复用现有购物清单离线新增方法（乐观写入 + outbox）。
      await _state.addShoppingItem(name, qty: qtyText);
      if (!mounted) return;
      setState(() => _addedKeys.add(key));
      _snack(qtyText.isEmpty ? '已将「$name」加入购物清单' : '已将「$name $qtyText」加入购物清单');
    } catch (e) {
      if (!mounted) return;
      _snack('加入购物清单失败：${_errorText(e)}');
    }
  }

  Color _statusColor(ColorScheme cs, String status) {
    switch (status) {
      case kPantryStatusExpired:
        return kDanger;
      case kPantryStatusSoon:
        return kWarning;
      case kPantryStatusFresh:
        return kSuccess;
      default:
        return cs.onSurfaceVariant;
    }
  }

  String _expiryText(String status, int? days) {
    if (status == kPantryStatusNoExpiry || days == null) return '未填写到期日';
    if (days < 0) return '已过期 ${-days} 天';
    if (days == 0) return '今天到期';
    return '$days 天后到期';
  }

  int _compareByRisk(Map<String, dynamic> a, Map<String, dynamic> b) {
    final ra = (a['risk'] as num?)?.toInt() ?? 0;
    final rb = (b['risk'] as num?)?.toInt() ?? 0;
    if (rb != ra) return rb - ra;
    final da = a['expiry_days'] as int?;
    final db = b['expiry_days'] as int?;
    final fa = da ?? 1 << 20;
    final fb = db ?? 1 << 20;
    if (fa != fb) return fa - fb;
    return normalizePantryName(a['name'])
        .compareTo(normalizePantryName(b['name']));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('库存预警'),
        actions: [
          IconButton(
            key: const ValueKey('pantry-insights-refresh'),
            tooltip: '刷新',
            icon: _refreshing
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
            onPressed: _refreshing ? null : _refresh,
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: _state,
        builder: (context, _) {
          final loading = _loading || _state.isSyncing;
          if (loading) {
            return ListView(
              key: const ValueKey('pantry-insights-loading'),
              padding: const EdgeInsets.all(kGapPage),
              children: const [
                AppAsyncView(
                  loading: true,
                  error: null,
                  isEmpty: false,
                  emptyBuilder: _noopBuilder,
                  child: SizedBox.shrink(),
                ),
              ],
            );
          }
          return _buildContent(context);
        },
      ),
    );
  }

  Widget _buildContent(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final rows = <Map<String, dynamic>>[
      for (final m in _state.pantryItems)
        if (!isPantryRowDeleted(m)) m,
    ];
    final data = computeKitchenInsights(rows, today: widget.today);
    final today = data['today'] as String;
    final items = (data['items'] as List).cast<Map<String, dynamic>>();
    final summary = (data['summary'] as Map).cast<String, int>();
    final suggestions = (data['shopping_suggestions'] as List)
        .cast<Map<String, dynamic>>();

    final expired = <Map<String, dynamic>>[
      for (final it in items)
        if (it['status'] == kPantryStatusExpired) it,
    ]..sort(_compareByRisk);
    final soon = <Map<String, dynamic>>[
      for (final it in items)
        if (it['status'] == kPantryStatusSoon) it,
    ]..sort(_compareByRisk);
    // 已过期 / 临期的食材已在上方展示，低库存分组只列其余低库存项，避免重复卡片。
    final lowOnly = <Map<String, dynamic>>[
      for (final it in items)
        if (it['low_stock'] == true &&
            it['status'] != kPantryStatusExpired &&
            it['status'] != kPantryStatusSoon)
          it,
    ]..sort(_compareByRisk);
    final others = <Map<String, dynamic>>[
      for (final it in items)
        if (it['status'] == kPantryStatusFresh ||
            it['status'] == kPantryStatusNoExpiry)
          if (it['low_stock'] != true) it,
    ]..sort(_compareByRisk);

    final total = summary['total'] ?? 0;
    final expiredCount = summary['expired'] ?? 0;
    final soonCount = summary['soon'] ?? 0;
    final lowCount = summary['low_stock'] ?? 0;

    final children = <Widget>[
      AppSummaryStrip(
        key: const ValueKey('pantry-insights-summary'),
        items: [
          AppSummaryItem(
            icon: Icons.kitchen_outlined,
            value: '$total',
            label: '食材',
            zero: total == 0,
          ),
          AppSummaryItem(
            icon: Icons.event_busy_outlined,
            value: '$expiredCount',
            label: '已过期',
            zero: expiredCount == 0,
          ),
          AppSummaryItem(
            icon: Icons.hourglass_bottom,
            value: '$soonCount',
            label: '临期',
            zero: soonCount == 0,
          ),
          AppSummaryItem(
            icon: Icons.shopping_basket_outlined,
            value: '$lowCount',
            label: '低库存',
            zero: lowCount == 0,
          ),
        ],
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(2, kGapItem, 2, 2),
        child: Text(
          '统计日 $today（北京时间）· 临期阈值 $kPantrySoonDays 天以内 · 风险分 0-100',
          style: TextStyle(
            fontSize: 11.5,
            height: 1.35,
            color: cs.onSurfaceVariant,
          ),
        ),
      ),
      const SizedBox(height: kGapCard),
    ];

    if (items.isEmpty) {
      children.add(
        AppCard(
          key: const ValueKey('pantry-insights-empty'),
          child: AppEmptyState(
            icon: Icons.kitchen_outlined,
            title: '还没有库存食材',
            message: '在「家庭厨房 · 库存」添加食材并填写数量、到期日或最低库存后，这里会自动提醒临期与补货。',
            actionLabel: '返回库存',
            onAction: () => Navigator.of(context).maybePop(),
          ),
        ),
      );
      return _scrollable(children);
    }

    final actionable = expiredCount + soonCount + lowCount > 0;
    if (!actionable && suggestions.isEmpty) {
      children.add(
        AppCard(
          key: const ValueKey('pantry-insights-all-good'),
          child: Row(
            children: [
              const Icon(Icons.verified_outlined, color: kSuccess, size: 22),
              const SizedBox(width: kGapItem),
              Expanded(
                child: Text(
                  '库存状态良好：没有过期、临期或低库存的食材。',
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.35,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (expired.isNotEmpty) {
      children.addAll(
        _itemSection(
          context,
          key: 'pantry-insights-section-expired',
          title: '已过期',
          subtitle: '建议尽快处理，确认不能食用后及时清理',
          items: expired,
        ),
      );
    }
    if (soon.isNotEmpty) {
      children.addAll(
        _itemSection(
          context,
          key: 'pantry-insights-section-soon',
          title: '即将过期（$kPantrySoonDays 天内）',
          subtitle: '优先食用，未消耗的已列入建议采购',
          items: soon,
        ),
      );
    }
    if (lowOnly.isNotEmpty) {
      children.addAll(
        _itemSection(
          context,
          key: 'pantry-insights-section-low',
          title: '低库存',
          subtitle: '当前数量低于最低库存，按最低库存的 2 倍补货',
          items: lowOnly,
        ),
      );
    }

    // 建议采购清单
    children.add(
      Padding(
        padding: const EdgeInsets.only(top: 4),
        child: AppSectionTitle(
          '建议采购清单',
          trailing: Text(
            '${suggestions.length} 项',
            key: const ValueKey('pantry-insights-suggestion-count'),
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
    if (suggestions.isEmpty) {
      children.add(
        AppCard(
          key: const ValueKey('pantry-insights-suggestions-empty'),
          child: Text(
            '暂无需要采购的食材。',
            style: TextStyle(
              fontSize: 12.5,
              height: 1.35,
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      );
    } else {
      for (final s in suggestions) {
        children.add(_buildSuggestionCard(context, s));
      }
    }

    if (others.isNotEmpty) {
      children.addAll(
        _itemSection(
          context,
          key: 'pantry-insights-section-others',
          title: '其他食材',
          subtitle: '按到期风险从高到低排列',
          items: others,
        ),
      );
    }

    return _scrollable(children);
  }

  Widget _scrollable(List<Widget> children) {
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        key: const ValueKey('pantry-insights-list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(kGapPage, kGapPage, kGapPage, 28),
        children: children,
      ),
    );
  }

  List<Widget> _itemSection(
    BuildContext context, {
    required String key,
    required String title,
    required String subtitle,
    required List<Map<String, dynamic>> items,
  }) {
    return [
      Padding(
        key: ValueKey(key),
        padding: const EdgeInsets.only(top: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppSectionTitle(
              '$title · ${items.length}',
              padding: const EdgeInsets.fromLTRB(2, 4, 2, 2),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(2, 0, 2, 6),
              child: Text(
                subtitle,
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.3,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            for (final it in items) _buildItemCard(context, it),
          ],
        ),
      ),
    ];
  }

  Widget _buildItemCard(BuildContext context, Map<String, dynamic> item) {
    final cs = Theme.of(context).colorScheme;
    final status = (item['status'] ?? kPantryStatusNoExpiry).toString();
    final risk = ((item['risk'] as num?)?.toInt() ?? 0).clamp(0, 100);
    final days = item['expiry_days'] as int?;
    final name = (item['name'] ?? '').toString().trim().isEmpty
        ? '未命名食材'
        : (item['name'] ?? '').toString().trim();
    final qty = (item['qty'] ?? '').toString().trim();
    final minQty = normalizeMinQty(item['min_qty']);
    final color = _statusColor(cs, status);
    final lowStock = item['low_stock'] == true;

    final parts = <String>[
      qty.isEmpty ? '未填写数量' : '数量 $qty',
      if (minQty > 0) '最低 ${formatQtyNumber(minQty)}',
      _expiryText(status, days),
    ];

    return AppCard(
      key: ValueKey('pantry-insight-item-${item['id'] ?? name}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    height: 1.25,
                    color: cs.onSurface,
                  ),
                ),
              ),
              if (lowStock) ...[
                const SizedBox(width: 6),
                _chip(context, '低库存', cs.primary),
              ],
              const SizedBox(width: 6),
              _chip(
                context,
                pantryStatusText(status).isEmpty
                    ? '未知'
                    : pantryStatusText(status),
                color,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            parts.join(' · '),
            style: TextStyle(
              fontSize: 12,
              height: 1.35,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Text(
                '到期风险',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: kGapItem),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    key: ValueKey('pantry-risk-bar-${item['id'] ?? name}'),
                    value: risk / 100.0,
                    minHeight: 6,
                    backgroundColor: cs.onSurface.withValues(alpha: 0.08),
                    valueColor: AlwaysStoppedAnimation<Color>(color),
                  ),
                ),
              ),
              const SizedBox(width: kGapItem),
              Text(
                '$risk',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: color,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _chip(BuildContext context, String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          height: 1.3,
          color: color,
        ),
      ),
    );
  }

  Widget _buildSuggestionCard(BuildContext context, Map<String, dynamic> s) {
    final cs = Theme.of(context).colorScheme;
    final key = (s['normalized_name'] ?? '').toString();
    final name = (s['name'] ?? '').toString().trim();
    final qtyText = (s['qty_text'] ?? '').toString().trim().isEmpty
        ? formatQtyNumber((s['suggested_qty'] as num?) ?? 1)
        : (s['qty_text'] ?? '').toString().trim();
    final reasons = <String>[
      for (final r in (s['reasons'] as List? ?? const [])) r.toString(),
    ];
    final added = _addedKeys.contains(key);

    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w700,
            height: 1.25,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(height: 3),
        Text(
          '建议采购 $qtyText',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            height: 1.3,
            color: cs.primary,
          ),
        ),
        if (reasons.isNotEmpty) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final r in reasons)
                _chip(
                  context,
                  kSuggestionReasonLabels[r] ?? r,
                  r == kReasonLowStock ? cs.primary : kWarning,
                ),
            ],
          ),
        ],
      ],
    );

    final button = FilledButton.tonalIcon(
      key: ValueKey('pantry-suggestion-add-$key'),
      onPressed: added ? null : () => _addSuggestion(s),
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        visualDensity: VisualDensity.compact,
        minimumSize: const Size(0, 36),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
      ),
      icon: Icon(added ? Icons.check : Icons.add_shopping_cart, size: 16),
      label: Text(added ? '已加入' : '加入购物清单'),
    );

    return AppCard(
      key: ValueKey('pantry-suggestion-$key'),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // 窄屏（卡片内宽 < 250）改为上下布局，避免按钮与文字挤压溢出。
          if (constraints.maxWidth < 250) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                info,
                const SizedBox(height: kGapItem),
                button,
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: info),
              const SizedBox(width: kGapItem),
              button,
            ],
          );
        },
      ),
    );
  }
}

Widget _noopBuilder(BuildContext context) => const SizedBox.shrink();
