// 「趋势与预算」页的纯数据视图：把 AppState.budgets 与当月支出汇总成本月预算总览。
// 不依赖 Flutter，便于单测。
//
// 约定与 AppState / home_sheets 一致：
// - budgets 行为 {id, month: 'YYYY-MM', category: '总预算' | 分类名, amount: 元}；
// - spentByCategory 中 '总预算' 键是当月总支出（元），其余键为各分类支出（元）。

/// 预算分类建议顺序（与记账分类保持一致，新增分类自动排在后面）。
const List<String> kBudgetCategoryOrder = [
  '总预算',
  '餐饮',
  '交通',
  '购物',
  '日用',
  '娱乐',
  '医疗',
  '住房',
  '学习',
  '其他',
];

class BudgetLine {
  final String category;
  final double budget;
  final double spent;

  const BudgetLine({
    required this.category,
    required this.budget,
    required this.spent,
  });

  double get remaining => budget - spent;
  bool get overBudget => budget > 0 && spent > budget + 0.005;
  double get progress => budget <= 0 ? 0 : (spent / budget).clamp(0.0, 1.0);
}

class BudgetOverview {
  final String month;
  final double totalBudget;
  final double totalSpent;

  /// 除「总预算」外的分类预算行，已按 [kBudgetCategoryOrder] 排序。
  final List<BudgetLine> categories;
  final bool hasTotalBudget;

  const BudgetOverview({
    required this.month,
    required this.totalBudget,
    required this.totalSpent,
    required this.categories,
    required this.hasTotalBudget,
  });

  bool get hasAnyBudget => hasTotalBudget || categories.isNotEmpty;
  double get remaining => totalBudget - totalSpent;
  bool get overBudget => totalBudget > 0 && totalSpent > totalBudget + 0.005;
  double get totalProgress =>
      totalBudget <= 0 ? 0 : (totalSpent / totalBudget).clamp(0.0, 1.0);
}

double _amount(dynamic raw) {
  if (raw is num) return raw.toDouble();
  return double.tryParse(raw?.toString() ?? '') ?? 0;
}

BudgetOverview buildBudgetOverview({
  required List<Map<String, dynamic>> budgets,
  required String month,
  required Map<String, double> spentByCategory,
}) {
  final monthRows = budgets
      .where((b) => (b['month'] ?? '').toString() == month)
      .toList();
  double? totalBudget;
  final categoryBudgets = <String, double>{};
  for (final row in monthRows) {
    final cat = (row['category'] ?? '总预算').toString().trim();
    final amount = _amount(row['amount']);
    if (amount <= 0) continue;
    if (cat == '总预算' || cat.isEmpty) {
      totalBudget ??= amount;
    } else {
      // 同一分类若有多条（历史脏数据），按累加处理不会丢预算。
      categoryBudgets[cat] = (categoryBudgets[cat] ?? 0) + amount;
    }
  }
  final hasTotalBudget = totalBudget != null;
  final resolvedTotalBudget =
      totalBudget ?? categoryBudgets.values.fold<double>(0, (a, b) => a + b);

  final categories = categoryBudgets.entries
      .map(
        (e) => BudgetLine(
          category: e.key,
          budget: e.value,
          spent: spentByCategory[e.key] ?? 0,
        ),
      )
      .toList();
  int orderOf(String cat) {
    final i = kBudgetCategoryOrder.indexOf(cat);
    return i < 0 ? kBudgetCategoryOrder.length : i;
  }

  categories.sort((a, b) {
    final c = orderOf(a.category).compareTo(orderOf(b.category));
    return c != 0 ? c : a.category.compareTo(b.category);
  });

  final totalSpent =
      spentByCategory['总预算'] ??
      categories.fold<double>(0, (sum, line) => sum + line.spent);

  return BudgetOverview(
    month: month,
    totalBudget: resolvedTotalBudget,
    totalSpent: totalSpent,
    categories: categories,
    hasTotalBudget: hasTotalBudget,
  );
}
