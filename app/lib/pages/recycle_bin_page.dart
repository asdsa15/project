import 'package:flutter/material.dart';

import '../services/api_client.dart';
import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../widgets/common/common.dart';

/// 回收站资源标识 → 中文名；未收录的资源在 [recycleResourceLabel] 中原样返回。
const Map<String, String> kRecycleResourceLabels = <String, String>{
  'transactions': '记账',
  'todos': '待办',
  'shopping_items': '购物清单',
  'shopping-items': '购物清单',
  'pantry-items': '库存',
  'pantry_items': '库存',
  'recipes': '菜谱',
  'meal-plans': '餐单',
  'meal_plans': '餐单',
  'goals': '目标',
  'subscriptions': '订阅',
  'assets': '资产',
  'trips': '足迹',
  'family_messages': '留言',
  'messages': '留言',
  'certificates': '证件',
  'daily_metrics': '健康指标',
  'metrics': '健康指标',
  'courses': '课表',
  'exams': '考试',
  'budgets': '预算',
  'inbox': '收集箱',
  'chores': '家务',
  'family_events': '纪念日',
  'events': '纪念日',
  'medications': '用药',
  'packages': '快递',
  'wishlist_items': '心愿',
  'wishlist': '心愿',
  'grades': '成绩',
  'weekly_reports': '周报',
  'reports': '周报',
  'ingredient-aliases': '食材别名',
  'ingredient_aliases': '食材别名',
};

/// 资源标识对应的中文名（为空返回空串，未知资源原样返回）。
String recycleResourceLabel(String resource) {
  final key = resource.trim();
  if (key.isEmpty) return '';
  return kRecycleResourceLabels[key] ?? key;
}

/// 资源标识对应的列表图标（未知资源用通用删除图标）。
IconData recycleResourceIcon(String resource) {
  switch (resource.trim()) {
    case 'transactions':
      return Icons.receipt_long_outlined;
    case 'todos':
      return Icons.check_circle_outline;
    case 'shopping_items':
    case 'shopping-items':
      return Icons.shopping_cart_outlined;
    case 'pantry-items':
    case 'pantry_items':
      return Icons.kitchen_outlined;
    case 'recipes':
      return Icons.menu_book_outlined;
    case 'meal-plans':
    case 'meal_plans':
      return Icons.calendar_month_outlined;
    case 'goals':
      return Icons.flag_outlined;
    case 'subscriptions':
      return Icons.autorenew_outlined;
    case 'assets':
      return Icons.account_balance_wallet_outlined;
    case 'trips':
      return Icons.flight_takeoff_outlined;
    case 'family_messages':
    case 'messages':
      return Icons.forum_outlined;
    case 'certificates':
      return Icons.workspace_premium_outlined;
    case 'daily_metrics':
    case 'metrics':
      return Icons.monitor_heart_outlined;
    case 'courses':
      return Icons.school_outlined;
    case 'exams':
      return Icons.assignment_outlined;
    case 'budgets':
      return Icons.savings_outlined;
    case 'inbox':
      return Icons.inbox_outlined;
    case 'chores':
      return Icons.cleaning_services_outlined;
    case 'family_events':
    case 'events':
      return Icons.celebration_outlined;
    case 'medications':
      return Icons.medication_outlined;
    case 'packages':
      return Icons.local_shipping_outlined;
    case 'wishlist_items':
    case 'wishlist':
      return Icons.favorite_border;
    case 'grades':
      return Icons.grade_outlined;
    case 'weekly_reports':
    case 'reports':
      return Icons.insert_chart_outlined;
    case 'ingredient-aliases':
    case 'ingredient_aliases':
      return Icons.spa_outlined;
    default:
      return Icons.delete_outline;
  }
}

String _two(int v) => v.toString().padLeft(2, '0');

/// 把服务端 `deleted_at`（ISO 8601，通常带 Z）格式化为本地时间 `yyyy-MM-dd HH:mm`。
/// 缺失/空白返回空串；无法解析时原样返回去掉首尾空白后的文本。
String formatRecycleDeletedAt(dynamic raw) {
  final text = (raw ?? '').toString().trim();
  if (text.isEmpty) return '';
  final dt = DateTime.tryParse(text);
  if (dt == null) return text;
  final local = dt.toLocal();
  return '${local.year}-${_two(local.month)}-${_two(local.day)} '
      '${_two(local.hour)}:${_two(local.minute)}';
}

/// 把异常转成给用户看的短文案（优先显示服务端 message，例如 409 冲突说明）。
String recycleErrorText(Object e) {
  if (e is ApiException) {
    final m = e.message.trim();
    return m.isEmpty ? 'HTTP ${e.statusCode}' : m;
  }
  final s = e.toString().trim();
  // `Exception('x')` → 'Exception: x'；`Exception()` 的空 message 会得到 'Exception:'。
  if (s.startsWith('Exception:')) {
    final rest = s.substring('Exception:'.length).trim();
    return rest.isEmpty ? '未知错误' : rest;
  }
  return s.isEmpty ? '未知错误' : s;
}

String _recycleItemKey(Map<String, dynamic> item) =>
    '${item['resource'] ?? ''}::${item['id'] ?? ''}';

/// 回收站：列出已删除（软删）的记录，支持单条恢复、下拉刷新与失败重试。
class RecycleBinPage extends StatefulWidget {
  const RecycleBinPage({super.key, required this.state});

  final AppState state;

  @override
  State<RecycleBinPage> createState() => _RecycleBinPageState();
}

class _RecycleBinPageState extends State<RecycleBinPage> {
  /// 首帧/点「重试」时为 true（整页 loading）；已有旧数据时保持列表可见。
  bool _loading = true;
  bool _inFlight = false;

  /// 最近一次加载失败的提示（成功时清空）。
  String? _error;

  /// 已恢复成功但列表刷新失败的条目：本地先隐藏，避免恢复后仍显示。
  final Set<String> _hiddenKeys = <String>{};

  /// 正在恢复中的条目（`resource::id`），用于禁用按钮、防重复点按。
  final Set<String> _restoring = <String>{};

  AppState get _state => widget.state;

  @override
  void initState() {
    super.initState();
    // 首帧先展示 loading，再异步拉取（不阻塞 initState）。
    _fetch(showSpinner: true);
  }

  void _snack(String msg) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg)));
  }

  List<Map<String, dynamic>> _visibleItems() {
    final all = _state.recycleItems;
    if (_hiddenKeys.isEmpty) return all;
    return all
        .where((e) => !_hiddenKeys.contains(_recycleItemKey(e)))
        .toList(growable: false);
  }

  Future<void> _fetch({bool showSpinner = false, bool notify = false}) async {
    if (_inFlight) return;
    _inFlight = true;
    if (showSpinner && mounted && (!_loading || _error != null)) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    bool ok = false;
    String? detail;
    try {
      ok = await _state.loadRecycleBin();
    } catch (e) {
      ok = false;
      detail = recycleErrorText(e);
    }
    _inFlight = false;
    if (!mounted) return;
    final hadItems = _visibleItems().isNotEmpty;
    setState(() {
      _loading = false;
      if (ok) {
        _error = null;
        _hiddenKeys.clear();
      } else {
        _error = detail != null && detail.isNotEmpty
            ? '加载回收站失败：$detail'
            : '加载回收站失败，请检查网络后重试';
      }
    });
    // 下拉刷新失败但仍有旧数据时，保留列表并用 SnackBar 明确提示。
    if (!ok && notify && hadItems) {
      _snack('刷新失败：${detail ?? '请检查网络后重试'}');
    }
  }

  Future<void> _refresh() => _fetch(notify: true);

  Future<void> _restore(Map<String, dynamic> item) async {
    final resource = (item['resource'] ?? '').toString();
    final id = (item['id'] ?? '').toString();
    final key = _recycleItemKey(item);
    if (_restoring.contains(key)) return;
    final label = recycleResourceLabel(resource);
    final rawTitle = (item['title'] ?? '').toString().trim();
    final name = rawTitle.isNotEmpty
        ? rawTitle
        : (label.isNotEmpty ? label : '记录');

    if (resource.isEmpty || id.isEmpty) {
      _snack('恢复失败：记录信息不完整');
      return;
    }

    setState(() => _restoring.add(key));
    try {
      await _state.restoreItem(resource, id);
      if (!mounted) return;
      setState(() => _hiddenKeys.add(key));
      bool refreshed = false;
      String? refreshDetail;
      try {
        refreshed = await _state.loadRecycleBin();
      } catch (e) {
        refreshed = false;
        refreshDetail = recycleErrorText(e);
      }
      if (!mounted) return;
      final detailSuffix = refreshDetail != null && refreshDetail.isNotEmpty
          ? '（$refreshDetail）'
          : '';
      if (refreshed) {
        setState(() {
          _hiddenKeys.clear();
          _error = null;
        });
        _snack('已恢复「$name」');
      } else {
        // 恢复已确认成功，只是列表没刷新成功：保留本地隐藏 + 失败横幅，提示下拉重试。
        setState(() {
          _error = '列表刷新失败$detailSuffix';
        });
        _snack('已恢复「$name」，但列表刷新失败$detailSuffix，请下拉重试');
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      final msg = recycleErrorText(e);
      if (e.statusCode == 409) {
        _snack('恢复冲突：$msg');
      } else {
        _snack('恢复失败：$msg');
      }
    } catch (e) {
      if (!mounted) return;
      _snack('恢复失败：${recycleErrorText(e)}');
    } finally {
      if (mounted) {
        setState(() => _restoring.remove(key));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('回收站'),
        actions: [
          IconButton(
            key: const ValueKey('recycle-refresh'),
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : () => _fetch(showSpinner: true),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: _state,
        builder: (context, _) {
          final items = _visibleItems();
          if (_loading && items.isEmpty) return _buildLoading(context);
          if (_error != null && items.isEmpty) return _buildError(context);
          if (items.isEmpty) return _buildEmpty(context);
          return _buildList(context, items);
        },
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 四态：loading / error / empty / list
  // ---------------------------------------------------------------------------

  Widget _buildLoading(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      key: const ValueKey('recycle-loading'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 12),
          Text(
            '正在加载回收站…',
            style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _scrollable({required Widget child}) {
    return RefreshIndicator(
      onRefresh: _refresh,
      child: LayoutBuilder(
        builder: (context, constraints) {
          return SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: kGapPage,
                    vertical: 24,
                  ),
                  child: child,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildEmpty(BuildContext context) {
    return _scrollable(
      child: AppEmptyState(
        key: const ValueKey('recycle-empty'),
        icon: Icons.delete_sweep_outlined,
        title: '回收站是空的',
        message: '删除的记账、待办等记录会先放在这里，可随时恢复到原处。',
      ),
    );
  }

  Widget _buildError(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return _scrollable(
      child: Column(
        key: const ValueKey('recycle-error'),
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.cloud_off_outlined, size: 52, color: cs.error),
          const SizedBox(height: 12),
          Text(
            '回收站加载失败',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: cs.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _error ?? '请稍后重试',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              height: 1.4,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            key: const ValueKey('recycle-retry'),
            onPressed: _loading ? null : () => _fetch(showSpinner: true),
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('重试'),
          ),
        ],
      ),
    );
  }

  Widget _buildList(BuildContext context, List<Map<String, dynamic>> items) {
    final cs = Theme.of(context).colorScheme;
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        key: const ValueKey('recycle-list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(kGapPage, kGapPage, kGapPage, 32),
        children: [
          if (_error != null)
            Container(
              key: const ValueKey('recycle-stale-banner'),
              margin: const EdgeInsets.only(bottom: kGapItem),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(kRadiusControl),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.cloud_off_outlined,
                    size: 16,
                    color: cs.onErrorContainer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '刷新失败，当前显示的是上次加载的内容',
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.35,
                        color: cs.onErrorContainer,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          for (final item in items)
            Padding(
              padding: const EdgeInsets.only(bottom: kGapItem),
              child: _buildItemCard(context, item),
            ),
        ],
      ),
    );
  }

  Widget _buildItemCard(BuildContext context, Map<String, dynamic> item) {
    final cs = Theme.of(context).colorScheme;
    final resource = (item['resource'] ?? '').toString();
    final id = (item['id'] ?? '').toString();
    final key = _recycleItemKey(item);
    final label = recycleResourceLabel(resource);
    final safeLabel = label.isEmpty ? '未知记录' : label;
    final rawTitle = (item['title'] ?? '').toString().trim();
    final title = rawTitle.isEmpty ? safeLabel : rawTitle;
    final summary = (item['summary'] ?? '').toString().trim();
    final deletedAt = formatRecycleDeletedAt(item['deleted_at']);
    final busy = _restoring.contains(key);
    // 标题与资源名相同时只显示一次（标题本身即资源中文名）。
    final showLabelPill = rawTitle.isNotEmpty && rawTitle != safeLabel;

    return AppCard(
      key: ValueKey('recycle-item-$resource-$id'),
      // 卡片间距由外层 Padding(bottom: kGapItem) 统一控制。
      margin: EdgeInsets.zero,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: cs.secondaryContainer,
              shape: BoxShape.circle,
            ),
            child: Icon(
              recycleResourceIcon(resource),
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
                  title,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
                if (showLabelPill) ...[
                  const SizedBox(height: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: cs.secondaryContainer,
                      borderRadius: BorderRadius.circular(kRadiusControl),
                    ),
                    child: Text(
                      safeLabel,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: cs.onSecondaryContainer,
                      ),
                    ),
                  ),
                ],
                if (summary.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    summary,
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.4,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
                if (deletedAt.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Icon(
                        Icons.schedule_outlined,
                        size: 13,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          '删除于 $deletedAt',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.tonalIcon(
            key: ValueKey('recycle-restore-$resource-$id'),
            onPressed: busy ? null : () => _restore(item),
            icon: busy
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.restore_from_trash_outlined, size: 16),
            label: Text(busy ? '恢复中' : '恢复'),
          ),
        ],
      ),
    );
  }
}
