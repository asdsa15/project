# 厨房 Feature Flag（批次 0.8：可整体隐藏厨房）

> 范围：只做「厨房」这一个客户端 UI 显示开关。server 未改，不触碰 kitchen-insights API、提醒任务、任何厨房/购物/库存数据。**不是权限或安全控制。**

## 1. 开关语义

| 项 | 值 |
| --- | --- |
| 开关名 | `显示厨房` |
| 对应服务 | `app/lib/services/kitchen_feature_flag.dart` 的 `KitchenFeatureFlag`（`ChangeNotifier`） |
| SharedPreferences 键 | `feature_kitchen_enabled`（常量 `kKitchenFeaturePrefsKey` / `KitchenFeatureFlag.prefsKey`） |
| 默认值 | `true`（`kKitchenFeatureEnabledByDefault`）：键不存在或类型损坏时 kitchen 保持可见，升级不改变老用户习惯 |
| 存储 | 仅本机 SharedPreferences，不参与服务端同步，无远程下发 |
| 进程内共享 | `KitchenFeatureFlag.instance`（`main.dart` 启动时调用 `ensureLoaded()`） |
| 注入 | 构造参数 `KitchenFeatureFlag({KitchenFlagStore? store})`；`ProfilePage(state:, kitchenFlag:)` 与 `showHomeAllFeaturesSheet(..., kitchenFlag:)` 均可选注入；`KitchenFeatureFlag.debugSetInstance()` 为测试钩子 |
| 存储抽象 | `KitchenFlagStore { Future<bool?> read(); Future<bool> write(bool); }`；实现 `SharedPreferencesKitchenFlagStore`、`MemoryKitchenFlagStore`（单测/可模拟失败） |
| 即时响应 | `setEnabled()` 立即更新 `enabled` 并 `notifyListeners()`；个人中心开关、全部功能面板均监听同一实例，无需重启；面板打开期间切换也会立即增删入口 |

### 失败回退

- **读取异常**（平台通道异常、类型损坏如字符串写入该 key）：`ensureLoaded()` 不抛出，`enabled` 回退为默认 `true`，`loaded=true`，`lastError` 记录可读原因（`debugPrint` 同时输出）。
- **写入失败**（`store.write` 返回 `false` 或抛异常）：`setEnabled()` 返回 `false`，内存值回退为默认 `true` 并通知 UI，`lastError` 记录原因；个人中心 SnackBar 提示「设置保存失败，已恢复默认显示厨房，请稍后重试」，开关回到开启。
- **读取期间用户已切换**：`setEnabled()` 递增写代数，较早发起的读取结果不会覆盖用户刚做的切换。

## 2. 入口位置（用户可达路径）

1. 底部导航「我的」→ 个人中心（`ProfilePage`，AppBar「复盘与设置」）→ 「主题配色与场景模式」卡片之后 → 卡片内的 `SwitchListTile`：
   - `key: ValueKey('profile_kitchen_feature_switch')`（`app/lib/pages/profile_page.dart:853-866`，key 在第 856 行）
   - 标题「显示厨房」
   - 副标题「关闭后隐藏厨房入口，数据与库存不会被删除，可随时重新开启」
   - 切换成功/失败后 `ScaffoldMessenger` 弹 SnackBar 反馈；切换调用 `_toggleKitchenFeature`（`profile_page.dart:77-91`）
   - 不依赖网络/服务端连接：`AppState` 离线状态也可显示与切换。
2. 厨房在 App 中的真实入口是首页 → 快捷区「全部功能」→ 底部面板「全部功能」→「家庭」分组 →「家庭厨房」→ `KitchenPage`（`app/lib/widgets/home/home_sheets.dart:690-698`）。关闭时该 `_FeatureItem` 条件构建整项省略。

> 说明：当前 `app/lib/main.dart` 底部导航只有「今日 / 行动记账 / 家庭 / 我的」4 个 tab，**厨房从来不是主导航 tab**，所以不需要动态改动 `IndexedStack`/`NavigationBar` 的索引映射；关闭开关后 4 个 tab 与索引保持不变。抽屉菜单也没有厨房入口。实际入口只在上述「全部功能」面板，因此在 `home_sheets.dart` 做了最小接线（新增可选 `kitchenFlag` 参数 + 条件项），这是唯一超出原定 4 个文件清单的改动，属于导航/入口页接线。

## 3. 关闭时隐藏了什么 / 没隐藏什么

**隐藏（仅 UI 入口）：**
- 「全部功能」面板「家庭」分组里的「家庭厨房」入口（默认面板与搜索面板均不出现；搜索「厨房」也不命中该入口）。
- 「最近使用」中的「家庭厨房」快捷块：最近使用列表按当前存在入口过滤（`_groups()` 已知 label 集合），关闭后自动消失；重新开启后若该 label 仍在 `recent_tools_v1` 中会恢复显示。
- 厨房页内 AppBar 的「库存预警」入口（`PantryInsightsPage`）随 `KitchenPage` 不可达而自然不可见；未改 `KitchenPage` 源码，未注册独立路由。

**没隐藏 / 没改动：**
- 不删除、不清空任何厨房、菜谱、餐单、购物清单、库存数据；不修改 `AppState` 的任何厨房业务方法。
- 不停止已存在的本地提醒/通知（如临期、补货提醒逻辑保持原样）。
- 不改 `server/`、不调用也不屏蔽 kitchen-insights 或其他服务端 API；服务端仍按原逻辑返回数据，重新开启后首屏/同步照旧。
- 不隐藏其它「家庭」入口（家庭协作、家庭空间、家庭相册）以及其它分组入口，不会造成整组消失或索引错位。
- 不隐藏首页其它卡片；未改厨房业务逻辑。
- 不是权限/安全控制：知道如何打开页面或调用 API 的人仍可访问数据；此开关只影响本机入口显示。

**重新开启：** 立即恢复上述入口，无需重启；持久化值写回 `true`。

## 4. 代码清单（绝对路径）

- `D:\AI AL\lifeos\app\lib\services\kitchen_feature_flag.dart`（新建）：`kKitchenFeaturePrefsKey`、`KitchenFlagStore`、`SharedPreferencesKitchenFlagStore`、`MemoryKitchenFlagStore`、`KitchenFeatureFlag`。
- `D:\AI AL\lifeos\app\lib\widgets\home\home_sheets.dart`（最小接线）：import；`showHomeAllFeaturesSheet` 与 `_AllFeaturesSheet` 新增可选 `kitchenFlag`；`_AllFeaturesSheetState` 监听/释放 flag；`_groups()` 的「家庭厨房」项条件构建（第 691 行）；面板 `initState` 调用 `ensureLoaded()`（第 497 行）。
- `D:\AI AL\lifeos\app\lib\pages\profile_page.dart`（最小接线）：import；`ProfilePage` 新增可选 `kitchenFlag`（第 24-25 行，默认兼容所有既有调用）；状态监听（第 44-46、72-74、95 行）；开关卡片（第 853-866 行）；`_toggleKitchenFeature`（第 77-91 行）。（行号按交付时文件；并行代理若在同文件增删会整体平移。）
- `D:\AI AL\lifeos\app\lib\main.dart`（最小接线）：import（第 12 行）；`initState` 中 `KitchenFeatureFlag.instance.ensureLoaded()`（第 43 行，不 await、不阻塞启动）。
- `D:\AI AL\lifeos\app\test\kitchen_feature_flag_test.dart`（新建，12 个用例）。
- 未修改 `server/`、`kitchen_page.dart`、`app_state.dart`、`api_client.dart` 及任何测试 fake。

## 5. 测试

### 自动化用例（`test/kitchen_feature_flag_test.dart`，12 个）

单元（8）：
1. 从未写入时默认 `enabled=true`、`loaded=false→true`、不产生写入；
2. 读取持久化 `false` 并在首次加载通知一次；重复 `ensureLoaded()` 不重复通知；
3. 读取持久化 `true` 无多余通知；
4. 读取异常回退 `true`、不抛出、`lastError` 可读；
5. 写入成功持久化、通知、同值幂等、新实例读回 `false`、再开启恢复 `true`；
6. 写入失败返回 `false`、回退默认 `true`、通知序列 `[false, true]`、`lastError` 可读；
7. `SharedPreferencesKitchenFlagStore` 真键 `feature_kitchen_enabled` 写入/读回（mock SharedPreferences）；
8. SharedPreferences 值类型损坏（字符串）时回退 `true`。

Widget（4）：
9. 真实 `showHomeAllFeaturesSheet` 面板：开启显示「家庭厨房」；同一面板未关闭的情况下 `setEnabled(false)` 立即隐藏，搜索「厨房」也不出现；「家庭协作 / 家庭相册 / 家庭空间」仍在；`setEnabled(true)` 立即恢复；
10. 持久化为 `false` 时面板首次打开即不显示「家庭厨房」，其余三组代表入口（足迹地图、家庭协作、回收站）仍在；
11. `ProfilePage(state:, kitchenFlag:)`：默认开启、标题/副标题正确；点击后立即 `flag.enabled=false`、store 写入 `false`、Switch 值更新、SnackBar 提示「已隐藏厨房入口…」；预置的 `state.pantryItems` 仍在；再次点击恢复 `true`、store 写入 `true`、SnackBar 提示「已重新显示厨房入口…」；数据仍在；
12. `ProfilePage` 写失败场景：开关保持/回到开启，SnackBar 提示「设置保存失败，已恢复默认显示厨房」。

### 实际执行结果（2026-12-20）

```powershell
cd "D:\AI AL\lifeos\app"
flutter analyze --no-pub lib/services/kitchen_feature_flag.dart lib/widgets/home/home_sheets.dart lib/pages/profile_page.dart lib/main.dart test/kitchen_feature_flag_test.dart
# → 10 issues found：0 error / 0 warning / 10 info
#   - 6 条为 profile_page.dart 既有的 use_build_context_synchronously info（导出按钮处，非本次新增代码）
#   - 其余为本仓 flutter/material.dart 的既有 deprecated_member_use info（工具链将 material 标为弃用，全仓普遍存在）
#   本次新增的 kitchen_feature_flag.dart 与 kitchen_feature_flag_test.dart 无 warning/error（测试文件仅 1 条 material 弃用 info）

flutter analyze --no-pub   # 全仓
# → 137 issues found，全部为 info，0 error / 0 warning（全仓既有 info，多为 material 弃用；本次新增/修改代码未引入 error/warning）

flutter test --no-pub test/kitchen_feature_flag_test.dart
# → 00:01 +12: All tests passed!

flutter test --no-pub test/kitchen_feature_flag_test.dart test/kitchen_test.dart test/widget_test.dart
# → 00:04 +34: All tests passed!（flag 12 + kitchen_test 21 + widget_test 1）
```

- 未修改 `_FakeAppState` 或任何既有测试 fake；`kitchen_test.dart`、`widget_test.dart` 原样通过。
- `widget_test.dart` 仍断言 4 个底部 tab（今日/行动记账/家庭/我的），未改动。

## 6. 未验证项 / 已知边界

- **真机/模拟器冷启动持久化**：未在 Android/iOS 真机上做「切换 → 杀进程 → 冷启动」手工验证；仅由 SharedPreferences mock 单测覆盖读写与恢复路径。
- **服务端远程下发 / 多端同步**：未做。开关是单机本地偏好；同账号其它设备不同步，服务端不感知。
- **与并行改动的合入**：`profile_page.dart`、`home_sheets.dart`、`main.dart` 由本代理最小 hunk 接线；若其他代理在相同区域插入卡片，合入时需确认三层（import / 字段 / UI 卡片）都在。当前已读最新内容后 apply_patch，未覆盖他人卡片。
- **直接深链/已打开页面**：无独立路由注册；若未来为 `KitchenPage` 增加 deep link 或 draw 入口，需要在对应入口同样读取 `KitchenFeatureFlag.instance.enabled`（或调用统一 helper）；当前仅「全部功能」面板一个入口，已覆盖。
- **写入失败后的持久值**：回退默认 `true` 是内存态；由于写入本身就失败，store 中可能仍是旧值（如 `false`），下次冷启动会按 store 旧值读取；这是存储不可用时的预期安全边界（本次不重试写入）。
