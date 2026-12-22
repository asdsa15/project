// 首页 v1.7：v1.6 智能生活入口不再常驻首页（去掉永久 NEW 卡片），
// 改为「全部功能」面板顶部的内联区块。八个工具一格直达（首页 → 全部功能 → 工具，
// 共 2 次点击），带一个小号「新」标记；每项都是真实页面。
import 'package:flutter/material.dart';

import '../../pages/anniversary_page.dart';
import '../../pages/assets_depreciation_page.dart';
import '../../pages/auto_record_guide_page.dart';
import '../../pages/health_page.dart';
import '../../pages/medication_page.dart';
import '../../pages/report_detail_page.dart';
import '../../pages/txn_rules_page.dart';
import '../../pages/wishlist_page.dart';
import '../../services/app_state.dart';

class HomeV16Tool {
  final IconData icon;
  final String label;
  final String keywords;
  final Widget Function() build;

  const HomeV16Tool(this.icon, this.label, this.keywords, this.build);
}

/// 八个智能生活工具（顺序即面板展示顺序）。首页「八项工具 ≤2 次点击」的唯一定义。
List<HomeV16Tool> homeV16Tools(AppState state) => <HomeV16Tool>[
  HomeV16Tool(
    Icons.health_and_safety_outlined,
    '自动记账健康',
    '自动记账 通知使用权 电池优化 自启动 权限 最近捕获 健康检查 capture',
    () => const AutoRecordGuidePage(),
  ),
  HomeV16Tool(
    Icons.monitor_heart_outlined,
    '健康趋势',
    '健康 步数 静息心率 睡眠评分 体重 血压 趋势 health',
    () => HealthPage(state: state),
  ),
  HomeV16Tool(
    Icons.price_change_outlined,
    '价格追踪',
    '价格追踪 心愿 历史最低 目标价 降价提醒 条码 查价 price',
    () => const WishlistPage(),
  ),
  HomeV16Tool(
    Icons.cake_outlined,
    '纪念日',
    '纪念日 倒数日 生日 周年 提醒 anniversary',
    () => const AnniversaryPage(),
  ),
  HomeV16Tool(
    Icons.summarize_outlined,
    'AI 报告',
    '报告 周报 月报 年度 AI 历史版本 report',
    () => ReportCenterPage(state: state),
  ),
  HomeV16Tool(
    Icons.rule_rounded,
    '记账规则',
    '记账 分类 规则 商户 关键词 自动归类 未分类 txn rules',
    () => const TxnRulesPage(),
  ),
  HomeV16Tool(
    Icons.medication_outlined,
    '家庭用药',
    '用药 药品 服药 提醒 家庭 medication',
    () => MedicationPage(state: state),
  ),
  HomeV16Tool(
    Icons.trending_down_rounded,
    '资产折旧',
    '资产 折旧 家电 设备 二手 残值 摊销',
    () => AssetsDepreciationPage(state: state),
  ),
];

/// 内联智能生活面板：[onOpenPage] 由宿主提供（全部功能面板里替换成同路由 push，
/// 避免把面板留在返回栈里）。首页不再挂载它，只在「全部功能」里出现。
class HomeV16Spotlight extends StatelessWidget {
  final AppState state;
  final void Function(Widget page)? onOpenPage;
  final bool showTitle;

  const HomeV16Spotlight({
    super.key,
    required this.state,
    this.onOpenPage,
    this.showTitle = true,
  });

  void _open(BuildContext context, Widget page) {
    if (onOpenPage != null) {
      onOpenPage!(page);
      return;
    }
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ts = MediaQuery.textScalerOf(context).scale(1.0);
    final tools = homeV16Tools(state);
    return Container(
      key: const ValueKey('home_v16_spotlight'),
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showTitle) ...[
            Row(
              children: [
                Icon(Icons.auto_awesome_rounded, size: 16, color: cs.primary),
                const SizedBox(width: 6),
                Text(
                  '智能生活',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '新',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      height: 1.2,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '八个工具，一格直达',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
          ],
          LayoutBuilder(
            builder: (ctx, constraints) {
              final cols = constraints.maxWidth < 300 || ts > 1.4 ? 3 : 4;
              final labelH = ts * 12 * 1.25;
              final tileH = (40 + 5 + labelH + 10).ceilToDouble();
              final rows = (tools.length + cols - 1) ~/ cols;
              return SizedBox(
                height: rows * tileH + (rows - 1) * 8,
                child: GridView.count(
                  crossAxisCount: cols,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  padding: EdgeInsets.zero,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  mainAxisExtent: tileH,
                  children: [
                    for (final t in tools)
                      Material(
                        color: cs.surfaceContainerLowest,
                        borderRadius: BorderRadius.circular(12),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: () => _open(context, t.build()),
                          // key 放在 InkWell 内层：测试用 ancestor(InkWell) 找到点击宿主，
                          // 宿主点击时也能用同一 key 定位整个 tile。
                          child: Padding(
                            key: ValueKey('home_v16_tool_${t.label}'),
                            padding: const EdgeInsets.symmetric(horizontal: 2),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Container(
                                  width: 36,
                                  height: 36,
                                  decoration: BoxDecoration(
                                    color: cs.primaryContainer.withValues(
                                      alpha: 0.65,
                                    ),
                                    borderRadius: BorderRadius.circular(11),
                                  ),
                                  child: Icon(
                                    t.icon,
                                    size: 18,
                                    color: cs.onPrimaryContainer,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  t.label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    height: 1.2,
                                    color: cs.onSurface,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}
