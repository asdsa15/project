# ds-theme · Design System 2.0 视觉语言 + 全局侧栏 Drawer 升级（v1.8 §2.5A / §2.5E）

> 负责代理：ds-theme　范围：`app/lib/theme/**`、`app/lib/main.dart`、`app/lib/widgets/app_drawer.dart`、`app/test/ds2_theme_test.dart`、`app/test/app_drawer_v18_test.dart`，外加因 token 数值变化而最小更新的 `app/test/common_widgets_test.dart`。未改 `pubspec.yaml`、未改其他页面/服务/模型，未 git commit。

## 1. 改动文件

| 文件 | 类型 | 说明 |
|---|---|---|
| `app/lib/theme/tokens.dart` | 改 | DS 2.0 色板/圆角/间距/阴影/字型 tokens；保留全部旧导出名，新增 `kTerracotta`、`kBgWarm`、`kBgDark`、`kCardLight`、`kCardDark`、`kSurfaceMuted(Dark)`、`kDividerLight`、`kSage`、`kCoral`、`kMist`、`kRadiusHero/kRadiusSheet`、`kPadCard`、`kShadowCard/kShadowHero`、`kTabularFigures`、`kTitleStyle/kSectionTitleStyle/kBodyStyle/kCaptionStyle/kAmountStyle/kTimeStyle` 及 `kSeedColorOf`、`kCardColorOf`、`kMutedSurfaceOf`、`kPageBackgroundOf`、`kCardShadowOf`、`kDividerOf` 等辅助函数 |
| `app/lib/theme/app_theme.dart` | 新建 | `buildLifeOsTheme({required Brightness brightness, required Color seed})`：唯一的持久 `ThemeData` 工厂，供 `main.dart` 的 `_buildTheme` 委托 |
| `app/lib/main.dart` | 改 | `_buildTheme` → `buildLifeOsTheme`；`Scaffold.drawer` 换成 `AppDrawer`；新增 `_toggleTheme()`（读写 `AppState` 深浅色）与 `_openSettingsFromDrawer()`（关抽屉 + `_index = 3`）；删除旧 `_buildDrawer`；`TodayPage/ActionPage/FamilyPage/ProfilePage` 构造签名未动 |
| `app/lib/widgets/app_drawer.dart` | 新建 | `AppDrawer` + `AppDrawerIds`（见 §2 API） |
| `app/test/ds2_theme_test.dart` | 新建 | 5 个测试：旧导出名与数值、5 个 seed 建主题、浅色主题、深色主题、Material 组件实际吸收主题 |
| `app/test/app_drawer_v18_test.dart` | 新建 | 9 个测试：头部/普通成员、分组与旧文案、快捷动作回调与占位提示、同步成功/失败、深浅切换换肤换文案、设置切 tab、厨房开关、真实页面 push、睡眠趋势 initialView |
| `app/test/common_widgets_test.dart` | 最小改 | 仅更新旧 token 断言：`kSeedColorOf('blue')=#B8623F`、`kDanger=#C25B52`、`kWarning==kCoral`、`kSuccess==kSage`、`kRadiusCard=20`、`kRadiusControl=14`、`kGapCard=12`、浅色 `kCardBorder=transparent`、深色 `kCardBorder=white .06`。其余断言未动 |

## 2. Design System 2.0 tokens

### 色板（浅 / 深）
- 页面底：`kBgWarm #F7F6F2` / `kBgDark #111318`；卡片：`kCardLight #FFFFFF` / `kCardDark #1B1F27`；弱底：`kSurfaceMuted #EFECE5` / `kSurfaceMutedDark #232833`；分隔：`kDividerLight #ECE8E0`。
- 主强调（默认 seed）暖陶土 `kTerracotta #B8623F`。`kSeedKeys` 保持 `['blue','green','purple','pink','grey']`（key 存储兼容），对应色依次为暖陶土 `#B8623F`、雾蓝灰 `#6E7F9B`、暖赭 `#C2924F`、灰玫瑰 `#B8737A`、石板灰 `#5E6876`（低饱和）。`kSeedColors` 与 `kThemeSeedColors` 首项均为暖陶土。
- 语义辅助色：鼠尾草绿 `kSage #6B927A`（收入/完成）、柔和珊瑚红 `kCoral #D07A6E`（超支/预警）、雾霾蓝 `kMist #7A91AC`（行程/日程）；`kDanger #C25B52`、`kWarning = kCoral`、`kSuccess = kSage`。
- `kCardBorder(cs)`：浅色 `Colors.transparent`，深色 `Colors.white.withValues(alpha: 0.06)`（极淡高光边）。
- `kCardShadowOf(cs)` / `kShadowCard`：浅色 `[BoxShadow(color: black .04, blurRadius: 12, offset: Offset(0, 4))]`，深色空列表（深色无投影、仅高光边）。

### 圆角 / 间距 / 字型
- `kRadiusHero 28`、`kRadiusCard 20`、`kRadiusControl 14`、`kRadiusSheet 24`。
- `kGapPage 12`、`kGapCard 12`（12–14dp 区间）、`kPadCard 16`、`kGapItem 8`。
- `kTabularFigures = [FontFeature.tabularFigures()]`；`kAmountStyle`、`kTimeStyle` 已带等宽数字；`kTitleStyle/kSectionTitleStyle/kBodyStyle/kCaptionStyle` 供页面复用。

### 全局 ThemeData（`lib/theme/app_theme.dart`）
- **Card**：浅色 `elevation 4 + shadowColor black .04 + color 纯白 + shape RoundedRectangleBorder(radius 20, side none)`；深色 `elevation 0 + color kCardDark + side white .06 + radius 20`。
- **AppBar**：浅色纯白/深色卡片色，`elevation 0 / scrolledUnderElevation 0`，无 surfaceTint 染灰，标题用 `kTitleStyle`。
- **NavigationBar / NavigationRail**：卡片色、`elevation 0`、indicator 用 seed 的柔和容器色、选中图标/标签用 seed。
- **InputDecoration**：浅色 `BorderSide.none`、填充弱底、radius 14、focus 用 seed；深色用极淡 white 边替代深灰硬线。
- **BottomSheet / Dialog**：卡片色、顶部圆角 24（Sheet）/ 24（Dialog）、`showDragHandle` 配色、背景 barrier 柔化。
- **Chip**：透明底或弱底、`BorderSide.none`、radius 14、label 用 seed/正文色。
- **FilledButton / ElevatedButton / OutlinedButton / TextButton / Switch / SnackBar / ListTile 图标**：主色暖陶土、圆角 14、无生硬描边；SnackBar 浮动圆角 14。
- 全部 `textTheme` 叠加 `kTabularFigures`（金额/时间等宽数字全局生效）。
- 页面无需修改即可受益于持久 Theme；旧代码里显式写 `Theme.of(context).colorScheme.primary` 的地方自动得到暖陶土。

## 3. 全局 Drawer（`AppDrawer`）

### 3.1 API（第二波接线注意）
```dart
AppDrawer({
  Key? key,
  required AppState state,
  required VoidCallback onOpenSettings,   // main: 关抽屉并切到「我的」tab
  required VoidCallback onToggleTheme,    // main: setTheme(nextDarkMode: !state.darkMode)
  VoidCallback? onGlobalSearch,           // 第二波「全局搜索」；未传 → SnackBar「即将开放」
  VoidCallback? onUniversalScan,          // 第二波「万能拍一拍」；未传 → SnackBar「即将开放」
  KitchenFeatureFlag? kitchenFlag,        // 缺省 KitchenFeatureFlag.instance
})
```
- `AppDrawerIds` 常量：`sync='drawer_v18_sync'`、`globalSearch='drawer_v18_global_search'`、`universalScan='drawer_v18_universal_scan'`、`comingSoon='drawer_v18_coming_soon'`、`themeToggle`、`settings`、`scroll`、`header`、`footer`，以及每个条目的 id（见 `ValueKey('drawer_v18_item_<id>')`）。测试可用 `find.byKey(ValueKey(AppDrawerIds.xxx))`。
- 第二波接入搜索/拍一拍时，只需在 `main.dart` 构造 `AppDrawer` 时传入 `onGlobalSearch` / `onUniversalScan`；传了回调就不再弹「即将开放」。若希望抽屉里不出现某分组，修改 `app_drawer.dart` 的 `_spaces()`。
- 同步：头部绿点（`drawer_v18_sync`，`InkWell` + 语义「同步状态：…，点击立即全量同步」）和旧入口 `立即全量同步`（`drawer_v18_sync_all`）都调用 `await state.syncAll()`；成功提示「全量同步完成」，抛错提示「同步失败，请稍后重试」；`_formatSync` 兼容 `lastSyncTime` 为 `String?`（用 `DateTime.tryParse`）。
- 厨房开关：跟随 `KitchenFeatureFlag`（传入的 `kitchenFlag` 或 `KitchenFeatureFlag.instance`，`AnimatedBuilder` 监听），关闭时隐藏「厨房与菜谱」条目；`AppState` 没有 `kitchenEnabled` 字段，以 `KitchenFeatureFlag` 为准。

### 3.2 条目 → 页面映射（全部为仓库中已存在的真实页面，无空页面；均 `Navigator.push` 后生效）

| 分组 | 条目文案 | 条目 id | 目标页面（构造） |
|---|---|---|---|
| 头部 | 头像 / 昵称 / 身份徽标 / 地区 / 同步绿点 | `header` / `sync` | 点击绿点 `await state.syncAll()`（不导航） |
| 快捷动作 | 全局搜索 | `global_search` | `onGlobalSearch` 回调；未接线 SnackBar「即将开放」 |
| 快捷动作 | 万能拍一拍 | `universal_scan` | `onUniversalScan` 回调；未接线 SnackBar「即将开放」（`comingSoon` key） |
| 日程与洞察 | 本周视图 | `week_view` | `WeekViewPage(state: state)`（`pages/week_view_page.dart`） |
| 日程与洞察 | 今日 AI 简报 | `today_briefing` | `BriefingDetailPage(state: state)`（`pages/briefing_detail_page.dart`） |
| 日程与洞察 | 报告中心 | `report_center` | `ReportCenterPage(state: state)`（`pages/report_detail_page.dart`） |
| 日程与洞察 | AI 周报与月度洞察 | `weekly_insight` | `WeeklyReportDetailPage(state: state)`（`pages/weekly_report_detail_page.dart`） |
| 日程与洞察 | 趋势与预算 | `trends` | `TrendsPage(state: state)`（`pages/trends_page.dart`） |
| 日程与洞察 | 睡眠 × 屏幕趋势与热力图 | `sleep_trends` | `TrendsPage(state: state, initialView: TrendsView.sleep)` |
| 财务与账单 | 今日待核对 | `today_reconcile` | `ReconcilePage(state: state)`（`pages/reconcile_page.dart`） |
| 财务与账单 | 未来 30 天固定开销 | `fixed_costs` | `FixedCostsPage(state: state)`（`pages/fixed_costs_page.dart`） |
| 财务与账单 | 自动记账与规则 | `txn_rules` | `TxnRulesPage()`（`pages/txn_rules_page.dart`） |
| 财务与账单 | 自动记账引导 | `auto_record_guide` | `const AutoRecordGuidePage()`（`pages/auto_record_guide_page.dart`） |
| 财务与账单 | 报销与垫付 | `aa_settlement` | `AaSettlementPage(state: state)`（`pages/aa_settlement_page.dart`） |
| 学习与工作 | 课表与作业 | `schedule_homework` | `SchedulePage(state: state)`（`pages/schedule_page.dart`） |
| 学习与工作 | 作业与截止 | `homework` | `HomeworkPage(state: state)`（`pages/homework_page.dart`） |
| 学习与工作 | 工作与轮班 | `work_shift` | `ShiftPage(state: state)`（`pages/shift_page.dart`） |
| 家庭与生活 | 家庭足迹 | `family_footprints` | `TravelPage(state: state)`（`pages/travel_page.dart`） |
| 家庭与生活 | 家庭相册 | `family_album` | `FamilyAlbumPage(state: state)`（`pages/family_album_page.dart`） |
| 家庭与生活 | 厨房与菜谱（受 KitchenFeatureFlag 控制） | `kitchen_recipes` | `KitchenPage(state: state)`（`pages/kitchen_page.dart`），flag 关闭时隐藏 |
| 家庭与生活 | 大件资产与证件 | `assets_depreciation` | `AssetsDepreciationPage(state: state)`（`pages/assets_depreciation_page.dart`） |
| 家庭与生活 | 大件资产折旧（兼容旧入口/旧测试文案） | `assets_depreciation_legacy` | 同上 `AssetsDepreciationPage(state: state)` |
| 家庭与生活 | 健康与用药 | `health_medication` | `HealthPage(state: state)`（`pages/health_page.dart`） |
| 家庭与生活 | 用药与服药打卡 | `medication` | `MedicationPage(state: state)`（`pages/medication_page.dart`） |
| 旧兼容区 | 模块开关：作息与屏幕监测 / 简报 AI 动态 / 整合家庭账单（仅管理员） / 立即全量同步 | `switch_metrics` / `ai_deals` / `admin_ledger` / `sync_all` | 直接调 `state.setEnableMetricsTracking` / `setShowAiDeals` / `setShowAdminFamilyLedger` / `state.syncAll()` |
| 底部固定栏 | 深浅色一键切换（文案在深色下为「浅色模式」、浅色下为「深色模式」） | `theme_toggle` | `onToggleTheme()` → main `_toggleTheme()` → `state.setTheme(nextDarkMode: !state.darkMode)` |
| 底部固定栏 | 设置 | `settings` | `onOpenSettings()` → main 关抽屉并 `_index = 3`（「我的」tab） |

> 说明：早期方案里「报销与垫付 / 未来 30 天固定开销 / 自动记账与规则」曾考虑落 SnackBar 或 ActionPage；落地时仓库已有对应独立页面（由并行代理创建并通过编译），所以直接接真实页面。`app/lib/pages/` 中如有页面类构造签名后续变化，只需同步调整 `app_drawer.dart` 中对应 `builder`。

### 3.3 布局与兼容
- 结构：固定头部（`drawer_v18_header`，含头像/昵称/身份徽标 `drawer_v18_role_badge`/地区/同步绿点）→ 固定快捷动作区 → 可滚动生活空间分组（`drawer_v18_scroll`）→ 模块开关区 → 固定底部栏（`drawer_v18_footer`）。
- 兼容旧测试文案：`今日 AI 简报`、`本周视图`、`报告中心`、`AI 周报与月度洞察`、`趋势与预算`、`睡眠 × 屏幕趋势与热力图`、`大件资产折旧`、`立即全量同步`、`模块开关`、`作息与屏幕监测`+`开启后显示卡片，支持手环/系统采集`、`简报 AI 动态`+`关闭后简报不展示 AI 羊毛区`、`整合家庭账单（仅管理员）`+`默认关闭，开启后汇总全家收支` 全部保留。
- 旧测试若用 `find.text('大件资产折旧')` 精确匹配，有独立兼容条目；新条目「大件资产与证件」同时存在。
- 模块开关用外层 `Material` 包裹（避免 `ListTile` 在非 Material 祖先下断言失败）。

## 4. 验证结果

| 命令 | 结果 |
|---|---|
| `flutter test --no-pub test/ds2_theme_test.dart test/app_drawer_v18_test.dart` | **+14: All tests passed!**（ds2_theme_test 5 + app_drawer_v18_test 9） |
| `flutter analyze --no-pub lib/theme lib/main.dart lib/widgets/app_drawer.dart test/ds2_theme_test.dart test/app_drawer_v18_test.dart test/common_widgets_test.dart` | **无 error / warning**；仅 7 条既有 info：`'package:flutter/material.dart' is deprecated ... Use package:material_ui/material_ui.dart instead`（本仓其他文件同款，非本次引入） |
| 直接依赖编译检查 `flutter analyze --no-pub lib/services/app_state.dart lib/pages/briefing_detail_page.dart lib/pages/trends_page.dart lib/pages/week_view_page.dart lib/pages/report_detail_page.dart lib/pages/kitchen_page.dart` | 无 error |
| `flutter test --no-pub test/common_widgets_test.dart` | **+11: All tests passed!**（首次因 travel 在途代码阻塞，travel 修复后重跑通过） |
| `flutter test --no-pub test/widget_test.dart` | **+1: All tests passed!**（`LifeOS app renders 4 bottom tabs`） |
| `flutter test --no-pub test/kitchen_test.dart` | **+21: All tests passed!** |
| `flutter test --no-pub test/recycle_bin_test.dart` | **+18: All tests passed!** |
| `flutter test --no-pub test/profile_v17_test.dart` | **+15: All tests passed!** |
| `flutter test --no-pub test/reports_v16_test.dart` | **+26: All tests passed!** |
| `flutter test --no-pub test/trends_v17_test.dart` | **+6: All tests passed!** |
| `flutter test --no-pub test/trends_views_test.dart` | **+14: All tests passed!** |
| `flutter test --no-pub test/home_compact_test.dart` | **仍失败（非本 scope，home 代理在途）**：见 §5.1；错误随其编辑变化。23:04 先报 `Found 2 widgets with key [<'home_card_quick'>]`；23:05–23:06 最新重跑 4 个用例失败：`Found 0 widgets with key [<'home_card_family'>]`、缺 `¥0.00`/`记作业`、缺 `home_quick_allFeatures`、缺 `home_card_quick`——即 home 代理正在改卡片渲染，四张卡键整体缺失 |

**新测试覆盖点**
- `ds2_theme_test.dart`：旧导出名全部保留且数值符合 DS 2.0；5 个 seed 都能建主题且 `colorScheme.primary` 跟随 seed；浅色主题（`kBgWarm` 底、纯白卡片、无描边、漫射阴影 alpha .04/blur 12/offset (0,4)、radius 20/14、等宽数字）；深色主题（`#111318` 底、`#1B1F27` 卡片、仅 white .06 高光边、无投影）；Material 组件实际吸收主题（Card / AppBar / NavigationBar / FilledButton）。
- `app_drawer_v18_test.dart`：管理员头部可见家庭账单开关、普通成员徽标为「家庭成员」且不见管理员开关；四组生活空间条目与旧入口文案齐全、快捷动作未接线提示「即将开放」；已接线调用回调不弹提示；立即全量同步/头部同步失败给出提示；底部深浅色切换真正换肤并换文案、设置关抽屉并切到「我的」tab；厨房开关关闭隐藏、重开恢复；点击条目关闭抽屉并 push 到真实页面；睡眠趋势条目导航到 `TrendsPage` 的睡眠视图。

## 5. 遗留 / 注意

1. **其他代理改动（已解决 / 仍遗留）**：
   - travel（已由 travel 代理修复，无需动作）：首次跑 `common_widgets_test.dart` / `widget_test.dart` 时曾因 `lib/pages/travel_page.dart:444/447`（`TravelMapCard` / `_openCity` 未定义）与 `lib/widgets/travel_interactive_map.dart:500/962-966`（`Path<LatLng>` 误用 `moveTo/lineTo/close`）编译失败；23:03 重跑时 travel 两文件 analyze 仅剩既有 `material.dart` deprecation info，`common_widgets_test` 与 `widget_test` 均通过。
   - **home（仍遗留，非本 scope）**：`app/test/home_compact_test.dart` 仍失败。该测试直接 pump `HomeView`（`test/home_compact_test.dart:335`，不经过 `main.dart` 的 Drawer/Theme），失败点在其 `_expectSevenCards`。首次运行报 `Found 2 widgets with key [<'home_card_quick'>]`（key 生成于 `lib/widgets/home/home_view.dart:539` 的 `ValueKey<String>('home_card_${visible[i].id}')`，当时 home 代理正在改 layout/visible 或 order）；随后 23:05–23:06 多次重跑仍在变化：`Found 0 widgets with key [<'home_card_family'>]: []`、`卡片 family 的显示/隐藏不符合预期`（`test/home_compact_test.dart:444`），进而 4 个用例失败并报缺 `¥0.00`、缺 `记作业`、缺 `home_quick_allFeatures`、缺 `home_card_quick`——说明 home 代理仍在编辑 `lib/utils/home_dashboard_model.dart`（layout/visible 模型）或 `lib/widgets/home/home_view.dart`（卡片渲染），卡片键整体时有时无。已告知 lead，请转 home 代理收尾后重跑；本代理未改 `home_view.dart`/`home_dashboard_model.dart`/`home_compact_test.dart`，该测试也不经过 `main.dart`/`AppDrawer`/`theme`。
   - 仓库中不存在 `home360_test.dart`、`app_shell*` 测试；所有直接 import `theme/tokens`、`theme/app_theme`、`widgets/app_drawer` 的测试及 grep 到 `LifeOsApp`/`openDrawer`/`drawer` 的测试均已在 §4 覆盖。
2. **`AppCard` 未在本 scope**：它显式 `elevation: 0` 且自带 `side`/`padding: EdgeInsets.all(kGapCard)`；全局 `CardTheme` 的阴影对显式 elevation 0 的 AppCard 不生效，其内边距因 `kGapCard` 从 14→12 变为 12dp（`kPadCard` 16 未自动应用）。如需让 AppCard 统一 16dp 内边距 + 漫射阴影，由后续代理在 `app/lib/widgets/common/app_card.dart` 改用 `kPadCard` / `kCardShadowOf`。既有 `common_widgets_test` 的尺寸断言已按新值验证（若 travel 修复后仍失败，以实际输出为准）。
3. **深浅色无系统跟随之外的新模式**：`_toggleTheme` 只在 `setTheme(nextBool)` 上取反 `state.darkMode`，与既有逻辑一致；若 `AppState.setTheme` 签名/字段有变需同步。
4. **第二波接线**：全局搜索、万能拍一拍目前为占位 SnackBar；传入 `onGlobalSearch` / `onUniversalScan` 即可。其余条目已全部接真实页面。
5. **API 变更汇总**：`kRadiusCard` 14→20、`kRadiusControl`（原 12）→14、`kGapCard` 14→12、`kGapPage`（沿用/调整后 12）、seed 首项与全部 seed 色值变更、`kDanger` 变为 `#C25B52`、`kWarning` 改为珊瑚红 `kCoral`、`kSuccess` 改为 `kSage`、浅色 `kCardBorder` 返回透明（原深灰描边）；`main.dart` 不再有 `_buildDrawer`（私有，外部无影响）；新增 `lib/theme/app_theme.dart` 的 `buildLifeOsTheme` 与 `lib/widgets/app_drawer.dart` 的 `AppDrawer`/`AppDrawerIds`。
