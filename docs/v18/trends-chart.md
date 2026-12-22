# trends-chart · v2.0 交互趋势图（fl_chart + 双视角）

> 代理：`trends-chart`　|　工作目录：`D:\AI AL\lifeos`　|　Flutter 工程：`app/`
> 方案依据：总方案 §4.3 闭环 3、§5.3、§6(T22)、§7 Batch 7；`docs/v18/CONTRACT.md` §0、§3
> 未执行 `git commit`。

## 1. 改动清单

| 文件 | 性质 | 说明 |
| --- | --- | --- |
| `app/lib/widgets/trends/trend_charts.dart` | 重写（1258 行） | 内部实现全部由 CustomPainter 改为 fl_chart 1.3.2（`LineChart` / `BarChart` / `PieChart`），预算进度条改为原生 Widget；新增 `refunds` / `granularity` / `centerLabel` 可选参数与 `TrendViewScope` 视角读取；自带点选/长按 Tooltip 覆盖层。`CustomPainter` 已无残留。 |
| `app/lib/widgets/trends/trend_view_math.dart` | 新建（560 行，纯 Dart） | 双视角口径计算：`TrendViewMode`、`TrendViewScope`、`TrendRefund`、`extractTrendRefunds`、`TrendRefundIndex`、`trendBucketView`、`trendTotalsForMode`、`trendNetCategories`、`trendBudgetForMode` 等。 |
| `app/lib/widgets/trends/trends_report_section.dart` | 最小增量（554 行） | 在区块内接线双视角切换：`_viewMode` 状态 + `TrendViewScope` + `SegmentedButton`（key `trends_view_mode_switch` / `trends_view_toggle_cashflow` / `trends_view_toggle_net`）；从 `state.transactions` 提取当前成员退款并传给三张图/预算；文案随视角联动。另为窄屏/大字体加了 `Flexible`+`ellipsis` 与 `FittedBox` 防溢出。默认现金流视角，旧文案与数值不变。 |
| `app/test/trends_chart_v18_test.dart` | 新建（964 行，13 个用例） | 见 §5。 |
| `docs/v18/trends-chart.md` | 新建 | 本文件。 |
| `docs/v18/patch-requests/trends-chart.md` | 新建 | 给 lead 的合入说明（无阻断项）。 |

**未改动**：`app/pubspec.yaml`、`app/pubspec.lock`、`main.dart`、`app_state.dart`、`api_client.dart`、`theme/tokens.dart`、`app/lib/pages/trends_page.dart`（当时正由其它代理修改，diff 约 +894/−126，在途不碰）、`app/test/trends_v17_test.dart`、`app/test/trends_views_test.dart`（既有测试零改动、全部通过）。服务端代码零改动。

## 2. 保留的对外接口（`trend_charts.dart`）

v1.6/v1.7 全部导出符号、构造参数、默认值与语义保留；v2.0 新增参数**全部可选且带默认值**，旧调用零改动：

| 符号 | 形态 | 说明 |
| --- | --- | --- |
| `kTrendPalette` | `const List<Color>` | DS 2.0 分类色：暖陶土 `kTerracotta` / 鼠尾草 `kSage` / 雾霾蓝 `kMist` / 珊瑚 `kCoral` + 4 个低饱和扩展色。 |
| `kTrendExpenseColor` / `kTrendIncomeColor` / `kTrendLossColor` / `kTrendWarnColor` | `const Color` | 分别 = `kTerracotta` / `kSage` / `kDanger` / `kWarning`（来自 `theme/tokens.dart`）。 |
| `trendColorForIndex(int index, {Brightness? brightness})` | 函数 | 取模防越界；深色模式向白色混合 22% 提亮。 |
| `ExpenseTrendChart({key, required points, showIncome = true, refunds = const [], granularity = 'day'})` | StatefulWidget | 支出/净消费折线 + 收入折线。 |
| `NetBarChart({key, required points, refunds = const [], granularity = 'day'})` | StatefulWidget | 各周期结余柱（收入 − 支出；两视角柱高一致）。 |
| `CategoryDonutChart({key, required categories, required total, centerLabel = '总支出'})` | StatefulWidget | 环形图 + Widget 中心合计 + 右侧图例（前 6 项 + 「另有 N 个分类」）。净消费视角由调用方传入 `trendNetCategories(...)` 结果与 `centerLabel: '净消费'`。 |
| `BudgetBarsChart({key, required items})` | StatelessWidget | 分类预算进度条（原生 `LinearProgressIndicator`，非坐标图）。 |

保留 key：`trend-expense-chart`、`trend-category-chart`、`trend-net-chart`、`trend-budget-chart`（区块内既有）；图表内部稳定 ValueKey（`trend-expense-line-<granularity>-<n>-<firstKey>-<lastKey>`、`trend-net-bars-…`、`trend-category-pie-<n>`）；Tooltip key：`trend-expense-tooltip`、`trend-net-tooltip`、`trend-category-tooltip`；预算行 `trend-budget-item-<i>`。
空态：折线/柱状 `points` 为空时不渲染 fl_chart（`Semantics` + 占位高度）；环形图 `categories` 为空或合计 ≤ 0 时画占位灰环且 `PieTouchData(enabled: false)`；`BudgetBarsChart` 空列表返回 `SizedBox.shrink()`。

## 3. fl_chart 版本与用法

- 版本：**fl_chart 1.3.2**（`app/pubspec.lock`：`version: "1.3.2"`；本机包源码 `C:\Users\asus\AppData\Local\Pub\Cache\hosted\pub.dev\fl_chart-1.3.2\lib\`）。按该版本实际 API 编写，未使用旧版 API。
- 图型映射：
  - `ExpenseTrendChart` → `LineChart(LineChartData)`：`lineBarsData`（支出/净消费暖陶土 2.4px + `belowBarData` 22%→0 渐变填充；收入鼠尾草 2.0px）、`FlGridData` 横向 4 档网格（零线加深）、`FlTitlesData`（左轴 `SideTitles.getTitlesWidget` 返回 `SideTitleWidget(meta: meta, space: 6)` + `formatCompactMoney` 刻度；底轴按最多 4/6 个下标显示 `point.label`；上/右 `showTitles: false`）、`FlBorderData(show: false)`、`LineTouchData(enabled: true, handleBuiltInTouches: false, touchSpotThreshold: 24, touchCallback: _onTouch)`。
  - `NetBarChart` → `BarChart(BarChartData)`：`alignment: BarChartAlignment.spaceAround`、`BarChartGroupData/BarChartRodData`（正值鼠尾草 / 负值珊瑚红，圆角 2，`barW = clamp(slot*0.55, 3, 20)`）、`BarTouchData(enabled: true, handleBuiltInTouches: false, touchExtraThreshold: EdgeInsets.symmetric(horizontal: 10, vertical: 14), touchCallback: _onTouch)`；底部日期标签用 Widget `Positioned` 行按 `anchorX(i)` 定位（与 `spaceAround` 布局公式一致：`eachSpace*(2i+1) + barW*(i+0.5)`）。
  - `CategoryDonutChart` → `PieChart(PieChartData)`：`centerSpaceRadius: 32`、每扇区 `radius: 20`、`sectionsSpace: 2`、`startDegreeOffset: -90`（12 点方向起顺时针）、`PieTouchData(enabled: ..., touchCallback: ...)`；中心合计是叠在 `IgnorePointer` 里的 Widget（`FittedBox` 防溢出）。「退款抵减」负值行用 `kTrendLossColor`。
  - `BudgetBarsChart` → 纯 Widget（`LinearProgressIndicator` + `Expanded` 文本 `ellipsis` + `Wrap`），颜色：正常 `kTerracotta`、接近上限 `kCoral`、超支 `kDanger`，深色同样提亮 22%。
- 命中/交互：没有使用 fl_chart 内置 Tooltip（`getTooltipItems` / `BarTouchTooltipData` 等），只使用它的触摸命中回调（`touchCallback`）驱动自绘的 **Widget Tooltip** `_ChartTip`（叠加在图表 `Stack` 内、`IgnorePointer` + `CustomSingleChildLayout` 贴锚点并收在卡片内）。原因：需要多行 DS2.0 样式气泡、大字体/320 宽自动换行、读屏与 `find.text` 可检索。触摸回调分类：
  - 选中：`FlTapUpEvent`、`FlLongPressStart`、`FlLongPressMoveUpdate`（取 `LineTouchResponse.lineBarSpots.first.spotIndex` / `BarTouchResponse.spot.touchedBarGroupIndex` / `PieTouchResponse.touchedSection.touchedSectionIndex`）。
  - 收起：未命中点的 `FlTapUpEvent`、`FlLongPressEnd`、`FlPanEndEvent`、`FlPanCancelEvent`、`FlTapCancelEvent`；切换视角（`TrendViewScope` 变化）/ 数据或粒度变化也会清空。
  - 外层 `Listener(onPointerDown)` 兜底：fl_chart 的轴标题层位于图表之上会吸收标题区域点击，pointer down 先清空旧选择，随后命中数据点时再由 `tap up` 选中——因此点轴标题、绘图区空白、卡片留白均可收起。
- 性能：每张图外层 `RepaintBoundary`；`LineChart`/`BarChart`/`PieChart` 使用稳定 ValueKey 避免数据更新时重建 State；点数 > 20 时不画所有圆点（`FlDotData.checkToShowDot` 只显示选中点）；底轴最多 6 个标签；无每帧 setState。180 天日数据用例通过（渲染 + 点选邻近点）。

## 4. 双视角口径与接线点

### 4.1 数据来源

- `GET /api/reports/trends` 只返回**现金流口径**：`TrendPointModel.expense/income/net`、`TrendCategory.amount`、`TrendBudget.totalSpent/items.spent`（服务端未改）。因此切换视角**不增发网络请求**（测试断言 `requests == ['day']`）。
- 退款在客户端从当前账本 `AppState.transactions` 提取：`extractTrendRefunds(transactions, ownerId: 当前成员 id)`（`trend_view_math.dart:128`）。识别范围是服务端 `isRefundTxn` 的同口径超集：
  - 跳过 `deleted_at != null`；`confirm_status` 非空且非 `confirmed` 跳过；`amount <= 0` 跳过；按 `owner_id` 过滤（行有 `owner_id` 且与当前成员不同时排除）；`occurred_at` 不可解析跳过。
  - 退款判定 `isTrendRefundRow`：`kind='refund'` 且 `type` 为 `income`/`refund`/空；或旧数据 `type='refund'`；或旧数据 `type='income'` 且 `category='退款'` 或备注以「退款」开头。普通收入、`transfer`/`repayment`、支出行不算退款。
  - 分类归属：`related_txn_no` 命中同账本未删交易的 `category` → 否则把 `related_txn_no` 当分类名 → 否则退款行自己的 `category`；空或 `退款` 归一为「未分类」(=`kTrendUncategorized`)。
- 退款按**北京自然日**（`utils/reconcile_merge.dart` 的 `beijingDayKey`）落入趋势桶：`TrendRefundIndex.build(refunds, points, granularity: …)`（`trend_view_math.dart:241`）；`inRange` 仅含落在窗口桶内的退款（用于折线、合计、分类）；`byMonth/byMonthCategory` 为全量退款按月归集（用于预算）。

### 4.2 两视角定义（`TrendViewMode`）

| 维度 | 现金流视角 `TrendViewMode.cashflow`（默认） | 净消费视角 `TrendViewMode.net` |
| --- | --- | --- |
| 支出 / 净消费 | 支出原值（实际发生额） | `支出 − 退款`（桶级、合计级一致） |
| 收入 | 收入原值（含退款入账） | `收入 − 退款`（净收入，退款不再重复计入收入） |
| 结余 | `收入 − 支出` | `净收入 − 净消费 = 收入 − 支出`（**两视角一致**） |
| 分类环形图 | 服务端原始 `categories` | `trendNetCategories(...)`：分类净额 = 该分类支出 − 归属该分类退款；净额 ≤ 0 的分类不进环，超出部分与无对应支出的退款合并为一条负值行「退款抵减」（`amount = -pool`，`count = 0`，`colorIndex = 7`，占比为负）；`sharePct` 分母为净消费合计 |
| 预算 | `data.budget` 原样 | `trendBudgetForMode(budget, refunds, net)`：当月已花/分类已花扣减**当月**退款（`max(0, spent - refunded)`），按服务端同公式重算 `remaining/usedPct/overBudget/nearLimit/status`（接近上限阈值 80%，状态「正常 / 接近上限 / 已用尽 / 超支」）；当月无退款原样返回 |
| 柱状图（结余） | 柱高 = 结余（两视角一致） | 同左；仅 Tooltip 中「支出」文案改为「净消费」并显示「退款抵减 -¥x」 |
| 折线图 Tooltip | 支出原值 / 收入 / 结余 / 有退款时「含退款入账 ¥x」 | 净消费 / 净收入 / 结余 / 有退款时「退款抵减 -¥x」 |

纯函数签名：`trendBucketView(TrendPointModel p, double refund, TrendViewMode mode) → TrendBucketView{expense,income,net,refund,grossExpense,cashIncome}`；`trendTotalsForMode({required mode, required totalsExpense, required totalsIncome, required totalsNet, refundInRange = 0}) → TrendTotalsView`；金额按分位四舍五入（`_r2` / `_r1`）。

### 4.3 接线点（均在 `app/lib/widgets/trends/`）

- `trends_report_section.dart`
  - `_TrendsReportSectionState._viewMode`（`trends_report_section.dart:44`，默认 `cashflow`）；`_switchViewMode`（`:146`）只 `setState` 不请求接口。
  - `build` 最外层包 `TrendViewScope(mode: _viewMode, child: Column(...))`（`:154`），故所有图表、空态、重试卡片都在作用域内。
  - 切换控件：`SegmentedButton<TrendViewMode>`（`:200`）：容器 key `trends_view_mode_switch`，两段 `ButtonSegment` 标签 `Text('现金流视角', key: trends_view_toggle_cashflow)` / `Text('净消费视角', key: trends_view_toggle_net)`，`selected: {_viewMode}`，外层 `Align + FittedBox(scaleDown)` 保证 320 宽/大字体不溢出。默认现金流 → 既有文案/断言零变化。
  - `_dataCards`（`:297`）：`owner = state.currentMember?['id']` → `extractTrendRefunds(state.transactions, ownerId: …)` → `TrendRefundIndex.build(...)` → `trendTotalsForMode` → `net ? trendNetCategories(data.categories, refundIndex.inRange, netTotal: totals.expense) : data.categories` → `trendBudgetForMode(data.budget, refunds, _viewMode)`；`monthRefund = net ? refundIndex.refundsInMonth(data.budget.month) : 0`。
  - 文案联动：卡片标题「支出趋势」↔「净消费趋势」；合计行「支出 ¥x」↔「净消费 ¥x」+（净视角且有退款时）「退款抵减 -¥x」；「收入 / 结余」按 `totals.income / totals.net`；图例「支出」↔「净消费」；分类卡右上「按支出金额」↔「按净消费金额」，中心标签「总支出」↔「净消费」，`total: totals.expense`；预算块净视角追加「已抵减当月退款 ¥x」。
  - 三个图表组件均新增 `refunds` + `granularity`（折线、柱状）透传；环形图用 `categories/total/centerLabel`；`BudgetBarsChart` 用换算后的 `budget.items`。
  - 窄屏/大字体加固：顶部「仅统计当前成员」与各卡片右上说明用 `Flexible + maxLines:1 + ellipsis + textAlign.end`；粒度/视角两个 `SegmentedButton` 包 `Align + FittedBox(scaleDown)`。
- `trends_page.dart`：**未改动**（在途）。`TrendsReportSection` 仍在其 `_buildFinanceView`（约 257 行）原位置挂载；区块自带切换控件与作用域，无需页面侧额外接线。
- 图表自身也可脱离页面使用：祖先无 `TrendViewScope` 时 `TrendViewScope.modeOf(context)` 返回 `cashflow`；直接包 `TrendViewScope(mode: TrendViewMode.net, child: …)` 即让组件按净额渲染（测试 `(c2)` 覆盖）。

> 说明：更彻底的做法是由服务端趋势接口直接返回净消费口径（避免依赖客户端已加载的流水分页完整性）。本批次未改服务端/接口；若当前账本只加载了部分历史流水，窗口内更早的退款可能未被提取到——这是当前口径的已知前提（`state.transactions` 包含当前成员可见的完整账本，区块原有预算/流水功能同样依赖它）。

## 5. 测试

### 5.1 新增 `app/test/trends_chart_v18_test.dart`（13 个用例，全部通过）

| # | 用例 | 覆盖 |
| --- | --- | --- |
| a | 四类图表：折线/柱状/环形由 fl_chart 渲染，预算进度为原生进度条 | `find.byType(LineChart/BarChart/PieChart)`、`LinearProgressIndicator`、数据点/扇区/柱数断言、旧 key 命中 |
| b | 折线图点选数据点弹出 Tooltip（数值+日期），切点更新，点空白收起 | 点选 → `trend-expense-tooltip` 含 `formatMoney` 数值与日期；换点数据更新；点轴区空白后消失 |
| b2 | 长按显示 Tooltip、松手收起；柱状图与环形图点选出现 Tooltip 并可收起 | `kLongPressTimeout` 长按 → 出现；松手消失；柱体点选/切柱；扇区点选显示分类/金额/占比；点环心收起 |
| c0 | 双视角纯函数 | 同一含 1 笔退款的数据：现金流=原值（支出 400 / 收入 500 / 结余 100），净消费=支出 400−50=350、收入 500−50=450、结余 100；桶级同口径；分类净额与「退款抵减」行；预算扣减与重算；退款超支出时分类不为负（仅一条 `-50` 的「退款抵减」对照项，总已花 `max(0,…)`） |
| c0b | 退款识别 | 仅已确认、未软删的 `kind='refund'`（或旧 `type='refund'`）入账；`pending`/软删/`expense`/`income`/`transfer`/`repayment` 排除；旧「退款」伪分类 → 未分类；`related_txn_no` 归属原支出分类；非本成员（`owner_id`）排除 |
| c1 | 区块内切换双视角 | 点 key `trends_view_toggle_net` → 标题「净消费趋势」、「净消费 ¥350」「退款抵减 -¥50」「收入 ¥450」「结余 ¥100」、分类卡「按净消费金额」、环形中心标签与金额、预算「已花 ¥350」同步变化；`LineChart` 折线数据/`PieChart` 扇区随之变化；`fake.requests == ['day']`（不重新请求）；点回 `trends_view_toggle_cashflow` 恢复原值 |
| c2 | 图表自身接入双视角 | `TrendViewScope(net)` 下折线/柱线数据与 Tooltip 按净额显示；无 scope 时为现金流 |
| d | 空数据 | 折线/柱状不渲染、环形占位环且触摸禁用、预算为空，无异常 |
| d2 | 区块空态 | 空态文案、不画假图；切换视角仍可用 |
| d3 | 单数据点 + 320 宽 + 大字体 2.0 | 四图渲染不溢出（`tester.takeException()` 为空）；单点仍可点选显示 Tooltip |
| d4 | 区块 320 宽 + 大字体 1.6 | 不溢出，双视角仍可切换 |
| e | 深色模式 | 四图渲染；数据系列颜色 = 亮色向白混合 0.22（如 `kTerracotta` → `0xFFC27E5F` 等）；Tooltip 底色 `inverseSurface`；出现/收起正常 |
| f | 180 天日数据 | 折线 180 个点完整渲染、点选邻近数据点不报错 |

辅助：`_pump`（宽/亮度/`TextScaler` 可配，`SingleChildScrollView` 包裹以捕获溢出异常）、`_pumpSection`、`_FakeTrendsReportService`（记录请求粒度）、`_linePointAt`（首尾点因落在 RenderBox 边界向内收 1px）、`_barPointAt`、`_piePoint`。

### 5.2 验证命令与结果（2026-12-20，本机实际执行）

```text
cd "D:\AI AL\lifeos\app"

flutter analyze --no-pub lib/widgets/trends test/trends_chart_v18_test.dart
  → Analyzing 2 items...  No issues found! (exit 0)

flutter test --no-pub test/trends_chart_v18_test.dart
  → +13: All tests passed! (exit 0)

flutter test --no-pub test/trends_chart_v18_test.dart test/trends_v17_test.dart test/trends_views_test.dart
  → +33: All tests passed! (exit 0)   # 13 新增 + 既有 v17/views 全过，既有测试文件零修改

flutter test --no-pub test/reports_v16_test.dart
  → +26: All tests passed! (exit 0)   # 回归：报告/趋势相关断言（含旧图表 key 与现金流默认文案）

flutter test --no-pub test/report_detail_v18_test.dart
  → +20 -1: Some tests failed. (exit 1)
   唯一失败：`ReportDetailPage · 流式重新生成 流式中途 error 事件：丢弃半成品预览，回退旧 generate 并显示降级标记`
   （report_detail_v18_test.dart:698）——属报告详情流式重新生成，与本代理改动的趋势图文件无引用关系，
   判定为其它代理在途/既有问题，未修改该文件与测试。
```

分析范围说明：`test/trends_v17_test.dart`、`test/trends_views_test.dart` 未改动故未单独列入 analyze；`trends_page.dart` 在途且未改动，未纳入 analyze。`git status` 显示 `app/lib/widgets/trends/`、`test/trends_*.dart` 为未跟踪的新文件（v1.7→v2.0 批次尚未提交），`trends_page.dart` 由其它代理修改（M）。

## 6. 遗留问题 / 降级说明

1. **预算进度条不是坐标图**：`BudgetBarsChart` 用原生 `LinearProgressIndicator` 行（非 fl_chart 图型），保留旧构造与颜色语义；原 `CustomPainter` 已移除。这是有意降级为纯 Widget，不是遗漏。
2. **Tooltip 为自绘 Widget 覆盖层**：复用 fl_chart 的触摸命中（`LineTouchData/BarTouchData/PieTouchData` 的 `touchCallback`），未使用 fl_chart 内置 tooltip 渲染。好处是文案可测、可读屏、按 DS2.0 token 统一；代价是锚点/避让由 `_TooltipLayoutDelegate` 自行计算（已测试 320 宽/大字体/深色/长按松手/点空白收起）。
3. **退款口径在客户端计算**：接口仍为现金流口径；`state.transactions` 需包含窗口内完整流水（当前成员）才能抵减全部退款。若后续服务端提供净消费口径接口，只需替换 `_dataCards` 的数据来源，`trend_view_math.dart` 可整体退役。
4. **无分类退款**进入「未分类」；退款超过对应分类支出的部分汇总为负值「退款抵减」行（`count=0`，不摊给其它分类、不产生负的净分类金额）。
5. **未改动 `trends_page.dart`**：其处于其它代理在途状态（diff 大）。当前区块自带切换控件与作用域，无需页面补丁；若 lead 后续把 `TrendsReportSection` 移出收支视图或调整参数，请保留 `state`（退款/成员依赖）与 `reportService` 传参。
6. `test/report_detail_v18_test.dart` 的 1 个失败与本任务无关（见 §5.2），请 lead 归口给对应代理复核。
