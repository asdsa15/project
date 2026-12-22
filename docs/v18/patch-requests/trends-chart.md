# patch-request：trends-chart（v2.0 交互趋势图）

> 提交者：`trends-chart` 代理　|　时间：2026-12-20
> 结论：**无阻断项**。本代理写范围全部在 `app/lib/widgets/trends/`（`trend_charts.dart`、新建 `trend_view_math.dart`、`trends_report_section.dart` 最小增量）与 `app/test/trends_chart_v18_test.dart`；**未改** `trends_page.dart`（在途）、`pubspec.*`、`main.dart`、`app_state.dart`、`api_client.dart`、`theme/tokens.dart`、既有 `trends_v17_test.dart` / `trends_views_test.dart` 及服务端。

## 1. lead 合入时需要知道的点

1. `app/lib/widgets/trends/trends_report_section.dart` 被本代理**原地最小增量**修改（当时 `git status` 为未跟踪、mtime 18:34，无其它代理在途编辑；这是唯一同时属于「区块/页面接线」的文件）。若 lead 或其它代理手上有它的旧副本，请以磁盘最新版为准，不要整文件覆盖；冲突时需保留的增量：
   - `import 'trend_view_math.dart';` 与 `_kExpenseColor = kTrendExpenseColor` / `_kIncomeColor = kTrendIncomeColor`；
   - `_TrendsReportSectionState._viewMode`（默认 `TrendViewMode.cashflow`）、`_switchViewMode(next)`（仅 `setState`，不重新请求）；
   - `build` 外层 `TrendViewScope(mode: _viewMode, child: Column(...))`；
   - 粒度切换下方的 `SegmentedButton<TrendViewMode>`：key `trends_view_mode_switch`，标签 key `trends_view_toggle_cashflow` / `trends_view_toggle_net`（外层 `Align + FittedBox(scaleDown)`）；
   - `_dataCards` 顶部的退款提取/合计/分类/预算换算（`extractTrendRefunds` → `TrendRefundIndex.build` → `trendTotalsForMode` → `trendNetCategories` → `trendBudgetForMode`），三张图的 `refunds` / `granularity` 透传，`centerLabel: net ? '净消费' : '总支出'`，`total: totals.expense`，`monthRefund`；
   - 文案联动：标题「支出趋势/净消费趋势」、合计「支出/净消费」+「退款抵减 -¥x」、图例、分类卡右上「按支出金额/按净消费金额」、「已抵减当月退款 ¥x」；
   - `_budgetBlock` 增加 `{double refundOffset = 0}` 可选参数；标题行 `Flexible + ellipsis` 与 `FittedBox` 防溢出。
2. `app/lib/widgets/trends/trend_charts.dart` 全量重写（fl_chart 1.3.2，保留全部 v1.7 导出符号/构造/默认值/key，新增可选参数 `refunds`、`granularity`、`centerLabel`）。`CustomPainter` 已移除。若合并基准上的 `trend_charts.dart` 还有其它代理的改动，请以本代理版本为准（本文件是趋势图唯一实现）。
3. `app/lib/widgets/trends/trend_view_math.dart` 为新建纯 Dart 文件（仅 `show BuildContext, InheritedWidget` 依赖 Flutter，计算函数不依赖 widget，可被服务端/其它测试复用）。
4. `app/test/trends_chart_v18_test.dart` 新建。既有 `trends_v17_test.dart` / `trends_views_test.dart` 零修改通过。

## 2. 页面侧（`app/lib/pages/trends_page.dart`）

- **不需要补丁**。`trends_page.dart` 仍按原参数在 `_buildFinanceView`（约 257 行）挂载 `TrendsReportSection(state: widget.state, reportService: …)`；区块自带视角状态、切换控件、`TrendViewScope` 与退款提取，切换视角不触发页面重建或网络请求。
- 若 lead 未来把 `TrendsReportSection` 改成无状态/换数据源：必须继续提供含 `currentMember` 与 `transactions` 的 `AppState`（退款金额与成员归属来自它），并在同一个 `TrendViewScope` 下渲染四张图；旧调用不包裹 scope 时默认现金流视角，行为与 v1.7 一致。

## 3. 验证快照（合入前复跑）

- `flutter analyze --no-pub lib/widgets/trends test/trends_chart_v18_test.dart` → No issues found!
- `flutter test --no-pub test/trends_chart_v18_test.dart test/trends_v17_test.dart test/trends_views_test.dart` → +33 All tests passed!
- `flutter test --no-pub test/reports_v16_test.dart` → +26 All tests passed!
- 另观察到 `test/report_detail_v18_test.dart` 有 1 个无关失败（`流式中途 error 事件：丢弃半成品预览…`，行 698），未触碰该文件，请归口对应代理。

详细口径/接口/API 用法/遗留问题见 `docs/v18/trends-chart.md`。
