# home-redo · 首页主界面布局重做（方案 §2.5B）

> LifeOS v1.8 · 执行代理 `home-redo` · 状态：完成（未 git commit）

## 1. 改动范围

| 文件 | 改动 |
| --- | --- |
| `app/lib/widgets/home/home_view.dart` | 重写为 v1.8 结构：无框顶部 + Hero 主卡 + 时间轴 + 快捷胶囊 + 按需浮现区 + 简报 + 底部「全部功能」 |
| `app/lib/utils/home_dashboard_model.dart` | 新增 v1.8 视图模型（`HomeDashboardData` 预算/待核对/提醒/家庭动态/时间轴数据，见 §4），保留 `HomeCard`/`HomeDashboardLayout` 兼容 |
| `app/lib/pages/today_page.dart` | 仅加可选 `onUniversalScan` / `onOpenAi` 并透传给 `HomeView`；其余弹层动作（记一笔、添待办、指标、地区、全部功能、刷新）原样保留 |
| `app/lib/widgets/home/home_sheets.dart` | **未改**（只复用其中已有的 `homeWeatherShort` 等 helper） |
| `app/test/home_v18_test.dart` | 新建，22 个用例（20 个 `testWidgets`，其中窄屏 2 个在 320/360 循环内 → 4 次执行） |
| `app/test/home_compact_test.dart` | 重写为 v1.8 精简回归套件，8 个用例（见 §5） |
| `docs/v18/home-redo.md` | 本文件 |

未改：`main.dart`、`theme/tokens.dart`、`profile_page.dart`、`app_state.dart`、`api_client.dart`、其它测试。**无需任何 patch-request**（`main.dart:124` 现有 `TodayPage(...)` 调用不传新可选参数即可编译运行）。

## 2. 视觉与布局（对应设计目标 1–6）

- **无框轻盈顶部**（`_buildHeader`，key `home_card_date`）：`M月d日` 30sp 粗体 + 星期，下面问候语、地点按钮（点击 `onPickRegion` 走原有三级地区选择）、天气图标 + 温度/天气（`12° 晴`）或离线回退文案（`homeWeatherShort(state.briefing)`，如「晴转多云」）。全部直接铺在暖底 `#F7F4EE`（暗色 `#111318`）上，无卡片、无边框、无阴影。右侧只有：同步状态小圆点（颜色/工具提示语义不变）+ 平铺的菜单按钮 `home_menu_btn`（`Icons.menu_rounded`，调用 `onOpenDrawer`）。
- **1 张核心 Hero 仪表卡**（key `home_hero_card`，外层列表 key 仍为 `home_card_metrics`）：白底 20dp 圆角 + 柔和阴影（alpha .04 / blur 12 / offset(0,4)，无 1px 描边）。内容：
  - 顶部「本月预算」+ 右侧「已用 ¥25.00」；
  - 大字号核心数字 `¥2,975.00`（预算剩余；超支时显示 `本月已超支` + `¥5.00` 并转珊瑚色；未设预算显示 `本月已支出` + `¥25.00` 与引导「还没有设置本月预算」）；
  - 柔和进度条（`home_hero_progress`，`FractionallySizedBox` 0..1，超支封顶 1.0 并转珊瑚）+ 百分比（`home_hero_percent`，无预算时不显示）；
  - 底部一行（可点，进原有趋势/预算页）：左侧「今日支出」+ `¥25.00`（`home_hero_today_amount`）；右侧待核对徽标（珊瑚胶囊「待核对 2 笔」）或「账目已清」。
  - 金额/百分比/时间统一 `FontFeature.tabularFigures()`；配色为本地 `_HomePalette`：暖陶土 `#C9785A`、鼠尾草 `#6F927F`、珊瑚 `#D95D4E`、雾霾蓝 `#4F7DA3`，不依赖任何新 token 名。深色模式按 `Theme.of(context).brightness` 切到 `#111318` 底 + `#1C1F24` 卡面。
- **轻盈时间轴「接下来」**（`home_card_today`）：标题 + 计数；最多 3 条今日最近日程（逾期待办 → 今日待办 → 今日课程 → 班次 → 今日截止作业 → 待接交任务，由模型 `schedule` 排好序，页面 `take(3)`）。每行：左侧等宽时间标签（如 `14:00` / `逾期 2 天`，右对齐、次级色）→ 细竖线（连续成线）→ 语义色圆点（逾期=珊瑚、课程=雾霾蓝、班次=陶土、交接=鼠尾草）→ 标题 + 第二行 tag/副标题。整行可点走原有路由。无内容时一行空态「今天暂无安排，享受留白吧」。
- **圆润快捷胶囊栏**（`home_card_quick`）：白色大圆角胶囊容器（阴影同 Hero），内部 `Row` 4 个 `Expanded` 胶囊，每格 28dp 浅色圆形图标底 + 标签（窄屏/大字体用 `FittedBox` 缩放不裁切、不换行）。键：`home_quick_expense` 记一笔 → `onQuickExpense`；`home_quick_scan` 万能拍一拍 → `onUniversalScan ?? SnackBar「万能拍一拍即将开放」`；`home_quick_todo` 添待办 → `onQuickTodo`；`home_quick_ai` 问 AI → `onOpenAi ?? Navigator.push(AiChatPage)`。
- **按需浮现区**（完全收起 = 不占位、不渲染，模型 `presentCards` 不含该卡）：
  - 「需要留意」（`home_card_reminders` / 内层 `home_attention_card`）：待核对账单（点击 → 原有对账）、快递取件（→ 原有家庭/快递路由）、临期/逾期提醒（逾期待办、今日截止作业、明天待到期待办、待接交任务等，来自模型 `reminders`）。**只要 `data.reminders` 非空或 `data.pendingCount > 0` 就显示**。
  - 「家庭动态」（`home_card_family` / 内层 `home_family_card`）：最新聊天 + 家人动态（来自模型 `family`）。仅在 `data.family` 有内容时显示。
  - 用户在「首页偏好」里 `hidden` 掉某卡时同样不渲染（待核对仍以徽标形式留在 Hero 上）。
- **今日简报**（`home_card_briefing`，保留 v1.7 简报卡）：`home_briefing_tile` + 未读角标 `home_briefing_badge`，点击进原有简报详情页；默认排在按需区之后。
- **底部**：「全部功能」圆角按钮 `home_all_features_btn` → 原有全部功能面板，v1.7 新工具（作业助手 / 我的排班 / 任务交接 / 对账 / 固定支出 / 本周视图 / 首页偏好 / 家庭聊天）与 v1.6 八项工具 + 纪念日（`home_v16_spotlight`、`home_v16_tool_<label>`）全部保留。
- **滚动**：整页 `ListView`（key `home_scroll`，`AlwaysScrollableScrollPhysics`），外层 `RefreshIndicator`（key `home_refresh`，`onRefresh` 原样透传），不再硬塞一屏。
- **间距**：卡片间 12–14dp、内边距 16dp、大圆角 20dp、卡片白底 + 柔和阴影，不用 1px 深色描边。

## 3. 对外 API / 兼容性

- `HomeView` 构造新增可选参数 `VoidCallback? onUniversalScan`（默认 null → SnackBar 占位）与 `VoidCallback? onOpenAi`（默认 null → 自行 push `AiChatPage`）；其余参数名/类型/必填性不变。
- `TodayPage` 构造新增同名可选参数并透传；**旧的必填参数调用方式完全兼容**（`main.dart:124` 无需改动即可编译）。
- **Lead / 第二波接线万能拍一拍**：在 `main.dart` 的 `TodayPage(...)` 上传 `onUniversalScan: () { ... Navigator.push(... UniversalScanPage ...); }`。`home_view.dart` 没有 import `UniversalScanPage` 或任何尚不存在的文件。
- `HomeCard` 枚举保留 7 个 id：`date / metrics / today / quick / reminders / family / briefing`（`metrics` = Hero 主卡，`today` = 「接下来」时间轴，`quick` = 胶囊栏）。`HomeDashboardLayout` / `heightOf` 的最小兼容实现保留（可编译），但 v1.8 首页不再使用固定高度约束：卡片高度完全由内容自然撑开。
- 旧偏好 `home_json` 的 `order / hidden / pinned` 语义保留；`quick` 不会被隐藏（模型 `visibleOrder` 中固定）。坏 JSON / 未知 id 安全回退默认顺序。
- 卡片滚动 key：`home_card_<id>` 由列表项 `KeyedSubtree` 唯一提供（`_buildQuick` 不再重复加同名 key）。

## 4. 模型 `home_dashboard_model.dart`（v1.8 增补）

- `HomeDashboardData`：`monthBudget`、`monthSpent`、`todaySpend`、`pendingCount`，派生 `budgetRemaining`、`budgetOver`、`budgetUsedRatio`（0..1 封顶）、`budgetUsedPercent`。
- `schedule`：今日日程条目列表（`tag / title / subtitle / timeLabel / urgent` 等），模型内已排序，首页只取前 3。
- `reminders`：待留意条目（待核对 / 快递 / 临期 / 交接 / 作业）；`pendingCount` 独立于 `reminders` 存在，因此 hidden 掉留意区仍能在 Hero 显示待核对。
- `family`：`{ latestMessage, moments }` 摘要，`isEmpty` 判断按需浮现。
- `fromState(AppState, {DateTime? now})` 为唯一入口；`presentCards` 决定按需区是否出现；`HomeDashboardLayout.compute` 不再参与布局。
- 天气仍走 `WeatherService`；测试用 `WeatherService.debugConfigLoader / debugDirectFetcher`（返回 null 即跳过真实网络）注入。

## 5. 验证

```
cd app
flutter analyze --no-pub lib/widgets/home lib/utils/home_dashboard_model.dart lib/pages/today_page.dart test/home_v18_test.dart test/home_compact_test.dart
→ 0 error, 0 warning（仅 info：SDK 对 package:flutter/material.dart 的 deprecated_member_use，整个仓库所有文件都有，非本次引入）
flutter test test/home_compact_test.dart test/home_v18_test.dart test/home_dashboard_model_test.dart test/home_layout_test.dart test/home_prefs_test.dart test/home_v16_spotlight_test.dart
→ 00:04 +111: All tests passed!
```

其它测试引用排查（`grep HomeView|TodayPage|HomeDashboardLayout|HomeCard|heightOf|本月预算|今日支出` 于 `app/test`）：只有 `home_compact_test.dart` 直接构造 `HomeView`；`ai_chat_v17_test / decor_actions_test / p13_pages_b_test / trends_v17_test / trends_views_test` 命中的只是趋势/预算页或聊天文案（「本月预算」「今日支出 ¥300.00」），与首页无耦合。`profile_v17_test` 等不 pump `TodayPage`。`home_v17_test.dart`、`home_redesign_test.dart` 在仓库中不存在（lead 提醒里提到的这两个文件未找到）；`home_compact_test.dart` 已按 v1.8 重写全绿，之前 `Found 2 widgets with key home_card_quick` 的重复 key 已修复（`_buildQuick` 不再包同名 `KeyedSubtree`）。

### `test/home_v18_test.dart`（20 个 `testWidgets` → 22 次执行，全部通过）

1. 顶部无框：日期/星期/地点/天气平铺，同步圆点 + 侧栏按钮在同一顶部区，无阴影卡片（注入 `WeatherNow` 显示 `12° 晴` + 太阳图标；侧栏按钮回调）。
2. Hero 主卡：预算余额/进度/今日支出/待核对徽标融合为一张卡，取代三等分格子（`¥2,975.00` 含 tabular figures、`今日支出 ¥25.00`、`待核对 2 笔`、`已用 ¥25.00`、`1%`、进度条宽度 = 25/3000、无描边、点「今日支出」走原回调）。
3. Hero 超支：珊瑚色提示已超支，进度条封顶 100%（`125%`、进度条 1.0）。
4. Hero 未设预算：展示本月已支出 + 去设置入口，不伪造进度。
5. Hero 无待核对：显示「账目已清」而不是徽标。
6. 时间轴「接下来」最多 3 条，取最近日程，已完成/过远不出现（时间标签语义化）。
7. 时间轴空态：无日程时一行友好提示，不留空白骨架。
8. 4 个快捷胶囊单行等宽：记一笔 / 万能拍一拍 / 添待办 / 问 AI。
9. 快捷动作回调：记一笔 / 添待办 / 侧栏 / 问 AI（注入 `onOpenAi`）。
10. 万能拍一拍：未注入回调 → SnackBar「万能拍一拍即将开放」兜底；注入回调 → 被调用且不出提示（同一用例两段）。
11. 按需浮现：有内容时「需要留意」「家庭动态」出现。
12. 按需浮现：无内容时两区完全收起（不占位、标题不出现，核心区仍在）。
13. 按需浮现独立判断：仅有家庭动态 → 只显示家庭动态；仅有待留意 → 只显示需要留意。
14. 整页自然滚动：首屏放不下不硬塞，逐段滚到底 7 张卡全部途经可达；底部简报（含未读角标、标题含「央行发布最新利率决议」）与「全部功能」hitTestable；点开面板含 v1.7 8 个工具、`home_v16_spotlight`、v1.6 8 个工具（含「纪念日」）。
15. 滚动后记忆：`home_json` 的排序/置顶/隐藏仍生效（`today` 置顶到 Hero 之前、`metrics` 在 `date` 之前、`family` 隐藏），坏 JSON 回退默认（date → Hero → 接下来，滚到底家庭/简报恢复）。
16. 隐藏「需要留意」：即使有待核对/快递，`home_json hidden` 也让它完全不渲染，但 Hero 仍显示 `待核对 2 笔`。
17. 深色模式：暖底转为深色底，文字与卡片不溢出。
18. 窄屏 320 / 360（循环）：完整数据下无溢出，Hero/时间轴/胶囊都在，卡片右边界 ≤ 屏宽，拍一拍标签不裁切，可滚动。
19. 窄屏 320 / 360（循环）+ 大字体 1.6x：自然增高可滚动、无 RenderFlex 溢出、滚到底无异常；4 胶囊被推到下方但滚动可达且同一行。
20. 课程场景：时间轴优先展示课程/班次语义信息，仍不超过 3 条。

### `test/home_compact_test.dart`（重写后 8 例，全部通过）

1. `TodayPage` 新签名：传入 `onUniversalScan/onOpenAi` 时渲染 `HomeView`，侧栏按钮 → `onOpenDrawer`，拍一拍 → `onUniversalScan`（不弹占位 SnackBar），问 AI → `onOpenAi`。
2. `TodayPage` 旧调用方式（不传新可选回调）仍渲染，拍一拍走 SnackBar 占位。
3. `home_json` 偏好 order/pinned/hidden + 坏 JSON 回退默认顺序（滚动到底确认家庭/简报恢复）。
4. 全部功能入口：滚到底点开，v1.7 8 个工具 + `home_v16_spotlight` + v1.6 8 个工具（含纪念日）一格直达；底部简报卡与未读角标保留。
5. 离线天气：实时获取不可用时顶部回退 `homeWeatherShort`（「晴转多云」），日期、图标、菜单按钮仍在。
6. 长辈模式 1.5x：360dp 下自然增高可滚动，7 张卡全部途经可达，无溢出，「全部功能」可点。
7. 空数据：Hero 渲染 `¥0.00`/「今日支出」/「账目已清」/「本月已支出」/「还没有设置本月预算」，时间轴空态，提醒/家庭不占位，4 胶囊仍在一屏内。
8. 下拉刷新：`RefreshIndicator.show()` 触发 `onRefresh` 回调。

## 6. 给 Lead 的说明 / 已知事项

- **无需 patch-request**：`main.dart` 不改也能编译；若第二波要接 `UniversalScanPage`，只需在 `main.dart` 给 `TodayPage` 传 `onUniversalScan`（`TodayPage` 已透传至 `HomeView`）。
- `home_compact_test.dart` 已重写：旧 v1.7 的固定高度断言（旧 7 卡顺序、旧 `home_quick_*` 键、旧三等分格子文案等）不再适用，改为守护仍保留的老能力；v1.8 新布局细节见 `home_v18_test.dart`。`home_dashboard_model_test.dart / home_layout_test.dart / home_prefs_test.dart / home_v16_spotlight_test.dart` 未改动且全绿。
- 分析器仅剩 info：`package:flutter/material.dart` 的 `deprecated_member_use`（SDK 全局弃用提示，含未改动的 `home_sheets.dart`、`home_v16_spotlight.dart`），不为本代理引入；`home_dashboard_model.dart` 内两处 `unnecessary_brace_in_string_interps` 已顺手清理。
- 未执行 git commit。
