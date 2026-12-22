# 自动记账权限引导（v1.6 · A.2）

> 对应总方案 A.2「自动记账权限引导」与 A.4 验收（未授权 → 引导 → 授权 → 回 App 自动变绿）。
> 原则：只在系统设置里申请，不在应用内弹权限对话框；任何原生跳转失败都兜底到应用详情页，不崩溃。

## 1. 交付内容

| 能力 | 位置 |
| --- | --- |
| 健康检查与设置跳转的原生实现 | `app/android/app/src/main/kotlin/com/lifeos/lifeos_app/MainActivity.kt`（`NativeBridge`，channel 仍为 `com.lifeos/native`） |
| 权限与包可见性声明 | `app/android/app/src/main/AndroidManifest.xml` |
| Dart 模型 / MethodChannel 封装 / 健康判定纯逻辑 | `app/lib/services/capture_health.dart`（新） |
| 四步状态向导页 + 可复用健康横幅 | `app/lib/pages/auto_record_guide_page.dart`（新） |
| 「我的」页入口 | `app/lib/pages/profile_page.dart`（新增 import、`AutoRecordHealthBanner`、`profile_auto_record_health_entry` ListTile） |
| 记账页横幅 | `app/lib/pages/action_page.dart`（仅在 `_buildLedger` 的 `_buildLedgerShortcuts(s),` 之后插入 `const AutoRecordHealthBanner(),` 与 import） |
| 测试 | `app/test/auto_record_guide_test.dart`（新，43 例） |

未触碰：`server/`、`PaymentParser.kt`、`PaymentNotificationListener.kt`、`payment_inbox_page.dart`、`pubspec.*`、`main.dart`、`ai_chat_page.dart`、`api_client.dart`。

## 2. 原生接口（`com.lifeos/native`）

在 `configureFlutterEngine` 的 `when (call.method)` 中新增 4 个分支，均为同步返回，不向 Flutter 抛异常：

| 方法 | 返回 | 行为 |
| --- | --- | --- |
| `isIgnoringBatteryOptimizations` | `Boolean` | `PowerManager.isIgnoringBatteryOptimizations(packageName)`；Android 6.0 以下没有 Doze，视为已放行（`true`）；异常返回 `false`。 |
| `openBatteryOptimizationSettings` | `Boolean` | ① 已放行 → 直接返回 `true`（不跳转）；② `checkSelfPermission(REQUEST_IGNORE_BATTERY_OPTIMIZATIONS) == GRANTED` 时先尝试 `ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`（带 `package:` URI 的系统确认弹窗）；③ 否则 / 无法解析 → `ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS`（系统电池优化列表，**无需权限**）；④ 仍失败 → 应用详情页。返回是否成功派发。 |
| `openAutoStartSettings` | `Boolean` | 按 `Build.MANUFACTURER` / `Build.BRAND` 选厂商候选组件（见 2.2），逐个 `resolveActivity` 成功后 `startActivity`；全部失败或非已知厂商 → 应用详情页（`ACTION_APPLICATION_DETAILS_SETTINGS`）。**不崩溃**，返回是否派发成功。 |
| `getCaptureHealth` | `String`（JSON） | 汇总通知使用权、电池优化、自启动能力、最近捕获时间与待处理条数（见 2.1）。 |

统一的 `startActivitySafely(intent)`：`intent.resolveActivity(packageManager) == null` 或任何 `Exception`（`ActivityNotFoundException` / `SecurityException` 等）都吞掉并返回 `false`，由调用方走下一级兜底。

### 2.1 `getCaptureHealth` JSON 契约

```json
{
  "notification_access": true,
  "battery_optimization_ignored": false,
  "battery_optimization_supported": true,
  "autostart_settings_available": "unknown",
  "manufacturer": "HONOR",
  "last_event_at": 1797800000000,
  "pending_payment_count": 2,
  "pending_review_count": 1
}
```

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `notification_access` | bool | `NotificationManagerCompat.getEnabledListenerPackages`（复用现有 `hasNotificationPermission()`）。 |
| `battery_optimization_ignored` | bool | 同 `isIgnoringBatteryOptimizations`。 |
| `battery_optimization_supported` | bool | `Build.VERSION.SDK_INT >= M`；为 `false` 时 UI 显示「无需设置」并禁用按钮。 |
| `autostart_settings_available` | string | Android 没有查询/读取自启动开关的标准 API，固定返回 `"unknown"`；UI 第 3 步始终显示「需手动确认」，并结合 `manufacturer` 给出厂商指引。不伪造「已开启」。 |
| `manufacturer` | string | `Build.MANUFACTURER`，用于选择厂商指引文案。 |
| `last_event_at` | number \| null | 最近一次**观察到**的支付通知时间，epoch 毫秒；从未捕获为 `null`。语义见 2.3。 |
| `pending_payment_count` | number | Listener 的 `queue_json` 条数（待确认入账）。 |
| `pending_review_count` | number | Listener 的 `review_queue_json` 条数（待人工核对）。 |

读取队列/解析失败时计数为 0、时间退化为水位值，权限字段仍正常返回；JSON 构造整体异常时返回 `"{}"`，Dart 侧解析为「不可用」安全默认。

### 2.2 自启动候选组件

| 厂商匹配（manufacturer/brand 小写包含） | 依次尝试的 ComponentName |
| --- | --- |
| `huawei` / `honor` / `hihonor` | `com.huawei.systemmanager/.startupmgr.ui.StartupNormalAppListActivity`、`.../.appcontrol.activity.StartupAppControlActivity`、`.../.optimize.process.ProtectActivity`、`com.hihonor.systemmanager/.startupmgr.ui.StartupNormalAppListActivity`、`.../.appcontrol.activity.StartupAppControlActivity` |
| `xiaomi` / `redmi` / `poco` | `com.miui.securitycenter/com.miui.permcenter.autostart.AutoStartManagementActivity` |
| `oppo` / `realme` / `oneplus` | `com.oplus.safecenter/.permission.startup.StartupAppListActivity`、`com.coloros.safecenter/.permission.startup.StartupAppListActivity`、`com.coloros.safecenter/.startupapp.StartupAppListActivity`、`com.oppo.safe/.permission.startup.StartupAppListActivity`、`com.oneplus.security/.chainlaunch.view.ChainLaunchAppListActivity` |
| `vivo` / `iqoo` | `com.vivo.permissionmanager/.activity.BgStartUpManagerActivity`、`com.iqoo.secure/.ui.phoneoptimize.AddWhiteListActivity`、`com.iqoo.secure/.safeguard.PurviewTabActivity` |
| 其他 | 再试一次小米入口，最后应用详情页 |

（表中 `...` 为对应包的完整类名，源码里是完整字符串。）

### 2.3 `last_event_at` 与水位机制

- Listener 未改动。`getCaptureHealth` 在 `MainActivity` 内用与 Listener 相同的 `synchronized(PENDING_TX_LOCK)` 读取 `PaymentNotificationListener.PREFS_NAME` 下的 `KEY_QUEUE` / `KEY_REVIEW` 两个 JSON 数组（只引用 Listener 已有的常量，不新增写入）。
- 对每个条目取 `post_time`（通知发出时间，epoch ms）与 `occurred_at`（ISO-8601 UTC，`yyyy-MM-dd'T'HH:mm:ss.SSS'Z'`）中的最大值。`post_time` 始终由 Listener 写入，`occurred_at` 作为兜底。
- 因为用户在 App 里确认/忽略后条目会从队列删除，只在队列里找「最近捕获」会在入账后丢失。因此 `MainActivity` 把自己观测到的最大值单调写入独立 SharedPreferences：`lifeos_capture_health` / `last_event_at_ms`，之后 `last_event_at = max(队列最大值, 水位)`。
- 结论：`last_event_at` 表示「LifeOS 已观测到（并保留水位）的最近一条支付通知发出时间」，不是入账时间、不是同步时间，也不读取短信收件箱。
- 已知边界：若 Listener 捕获的条目在客户端**从未调用过** `getCaptureHealth` 之前就被清除（例如旧版本残留、或数据被手动清空），这一段捕获不会进入水位。本版本中，打开「自动记账健康」页、出现横幅的「我的」/ 记账页都会立即调用 `getCaptureHealth`，正常路径下确认入账前都已有水位。若未来需要绝对精确，可在 Listener 入队处追加写一个持久化的 `last_notified_at`（需改 Listener，不在本任务范围）。
- 清空 App 数据 / 清除应用缓存会同时清掉水位与队列，健康页回到「尚未捕获」，符合预期。

### 2.4 Manifest 变更

```xml
<uses-permission android:name="android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS" />
```

- 用途：让 `ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 能向用户展示系统确认弹窗（自动记账属于「必须持续在后台监听通知」的核心功能）。
- 若该权限被移除或未授予，`openBatteryOptimizationSettings` 自动退到 `ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS` 列表页，不会抛 `SecurityException`。
- 新增 `<queries>` 包可见性：`com.huawei.systemmanager`、`com.hihonor.systemmanager`、`com.miui.securitycenter`、`com.oplus.safecenter`、`com.coloros.safecenter`、`com.oppo.safe`、`com.oneplus.security`、`com.vivo.permissionmanager`、`com.iqoo.secure`。Android 11+ 若不在 `<queries>` 中声明，`resolveActivity` 会因包可见性过滤返回 `null`，厂商入口永远无法命中。
- 注意：上架 Google Play 时 `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 属于需说明用途的敏感权限（本应用为家庭自用/侧载场景，风险可接受；如需上架可移除该权限，功能自动降级为列表页，无代码改动）。

## 3. Flutter 侧

### 3.1 `app/lib/services/capture_health.dart`

- 常量：`kNativeChannelName = 'com.lifeos/native'`、`kCaptureStaleAfter = Duration(hours: 24)`。
- 模型 `CaptureHealth`：`available`、`notificationAccess`、`batteryOptimizationIgnored`、`batteryOptimizationSupported`、`autostartSettingsAvailable`、`manufacturer`、`lastEventAt`（本地时区 `DateTime?`）、`pendingPaymentCount`、`pendingReviewCount`；派生 `pendingTotal`、`captureAge(now)`（负值归零）。
- `CaptureHealth.unavailable()`：全 false、`lastEventAt=null`、`available=false`。
- `CaptureHealth.fromNative(dynamic raw)`：接受 JSON 字符串或 `Map`；宽容解析字符串布尔/数字、非负整数计数、epoch ms 或 ISO-8601 字符串；`null`/空/非 JSON/非 Map 一律 `unavailable()`，不抛异常。缺失的 `battery_optimization_supported` 默认 `true`（与原生始终返回该键一致），缺失的 `autostart_settings_available` 归一为 `'unknown'`。
- `CaptureHealthService({MethodChannel? channel})`：
  - `fetch()` → `getCaptureHealth`，任何异常（`PlatformException`、`MissingPluginException`、`TypeError` 等）→ `unavailable()`。非 Android 平台没有该 channel 实现，天然走此分支，不误报「未开启」。
  - `isIgnoringBatteryOptimizations()` → bool；异常 `false`。
  - `openNotificationSettings()` → 调既有 `openNotificationSettings`；`openBatteryOptimizationSettings()`；`openAutoStartSettings()`。返回原生结果是否 `!= false`；异常 `false`。不向上抛。
- 纯逻辑（便于测试与复用）：
  - `autoRecordOverall(health, {now, staleAfter})` → `unavailable | notificationOff | needsKeepAlive | waitingFirstCapture | stale | healthy`，优先级：不可用 > 通知未开 > 超 24h > 未加电池白名单 > 从未捕获 > 正常。
  - `captureFreshness(health, {now, staleAfter})` → `unknown | never | fresh | stale`；超过 24h（严格大于，`24h` 整仍算新鲜）为 stale，未来时间不算过期。
  - `autoRecordBannerReason(health, {now})` → `none | notificationOff | waitingFirstCapture | stale`。
  - `formatCaptureAge(last, now)`（尚未捕获 / 刚刚 / N 分钟前 / N 小时前 / N 天前）、`formatCaptureTime(last)`（`yyyy-MM-dd HH:mm` 本地时间）、`autostartGuidance(manufacturer)`（荣耀/华为、小米/红米、OPPO/realme/一加、vivo/iQOO、三星、通用）。

### 3.2 引导页 `AutoRecordGuidePage`（`/auto-record-guide` 语义，`MaterialPageRoute` 直接 push）

- `const AutoRecordGuidePage({super.key, CaptureHealthService? service, DateTime Function()? now})`；不传 `service` 用真实 channel。
- 结构：`Scaffold` + AppBar「自动记账健康」+ 右上角刷新按钮（`guide_refresh`）→ `RefreshIndicator`（下拉刷新）→ `SingleChildScrollView` + `Column`（内容固定四步，不用懒加载列表）：
  1. 整体状态总结卡（`guide_summary`）：图标 + 标题 + 说明；正常 / 等待首捕 / 需保活时用 `primaryContainer` 底色。
  2. 隐私承诺条（`guide_privacy`）：「支付通知只在本机解析金额、方向和时间，不保存也不上传通知原文；识别结果由你确认后才入账。」
  3. 四步卡片（每步：序号 + 图标 + 标题 + 状态 pill + 说明 + 操作按钮）：

| 步骤 | Key | 状态文案 | 说明来源 | 按钮 |
| --- | --- | --- | --- | --- |
| 1 通知使用权 | `guide_step_notification` | 已开启 / 未开启 / 无法读取 | `notification_access`；未开启时说明如何找到 LifeOS 并允许通知使用权 | 「去设置」(`guide_action_notification`) → `openNotificationSettings` |
| 2 电池优化白名单 | `guide_step_battery` | 已加入白名单 / 未加入白名单 / 无需设置 / 无法读取 | `battery_optimization_ignored` + `battery_optimization_supported`；系统不支持时禁用按钮 | 「去设置」(`guide_action_battery`) → `openBatteryOptimizationSettings` |
| 3 自启动 / 后台运行 | `guide_step_autostart` | 需手动确认（原生 `unknown`，无标准 API，不伪造状态） | 厂商指引 `autostartGuidance(manufacturer)` + 告知系统无检测接口，以「最近捕获」是否持续更新为准 | 「去设置」(`guide_action_autostart`) → `openAutoStartSettings` |
| 4 最近捕获健康 | `guide_step_capture` | 已捕获 / 超过 24 小时 / 尚未捕获 / 无法读取 | `last_event_at` 相对时间 + 绝对时间；待处理条数「本机待确认 N 笔，待人工核对 M 笔。」（`available=false` 时不显示条数） | 「重新检测」(`guide_action_capture`) → 重新 `fetch` |

- 整体状态标题：`unavailable`「暂时无法读取自动记账状态」；`notificationOff`「自动记账未开启」；`needsKeepAlive`「自动记账已开启，建议完成保活设置」（从未捕获时为「已开启通知使用权，建议完成保活设置」）；`waitingFirstCapture`「已开启，等待第一条支付通知」；`stale`「超过 24 小时未捕获到支付通知」；`healthy`「自动记账运行正常」。
- 首次进入只有首帧显示 `CircularProgressIndicator` + 「正在检测自动记账状态…」；之后刷新保留旧数据避免闪烁；并发 `_load` 用递增序号丢弃过期结果。
- 刷新时机：`initState`；`WidgetsBindingObserver.didChangeAppLifecycleState(resumed)`（从系统设置返回前台自动重查，后台/paused 期间不请求）；下拉刷新；AppBar 刷新；第 4 步「重新检测」。
- **不弹任何对话框**：不做弹窗提醒、不请求应用内权限弹窗。设置跳转返回 `false` 或抛异常时只显示一条 SnackBar：「无法自动打开系统设置，请手动前往系统设置：{提示}」。`_opening` 防重复点击。
- 始终显示四步，即使原生不可用也只是状态变为「无法读取」并禁用电池按钮（无法确认支持与否），其余按钮仍可尝试跳转。
- 窄屏 320dp + 1.5× 字号无溢出（见测试）。

### 3.3 可复用健康横幅 `AutoRecordHealthBanner`

`const AutoRecordHealthBanner({super.key, CaptureHealthService? service, DateTime Function()? now, AutoRecordBannerStore? store, VoidCallback? onOpenGuide})`，带 `WidgetsBindingObserver`：

- 独立拉取 `fetch()`（任何失败 → 不显示、不崩溃）；`resumed` 时自动重查，从引导页返回（`.then`）也重查。
- 仅 `available == true` 且命中以下原因才显示（`Container`，`colorScheme.primaryContainer` 背景 + `onPrimaryContainer` 前景，圆角 `kRadiusControl = 12`，`margin: bottom kGapCard`）：
  - `notificationOff`：标题「自动记账未开启」，按钮「去开启」；
  - `waitingFirstCapture`：标题「自动记账已开启，等待第一条支付通知」，按钮「去验证」；
  - `stale`（严格超过 24h）：标题「超过 24 小时未捕获到支付通知」，按钮「查看保活设置」。
  - 仅电池未加白名单但最近有捕获：**不显示**（避免打扰，留给引导页第 2 步提示）。
- 按钮（`auto_record_banner_action`）与关闭（`auto_record_banner_dismiss`，tooltip「关闭提醒」）；默认操作是 push `AutoRecordGuidePage(service: 同一个 service, now: 同一个 now)`，也支持注入 `onOpenGuide`。
- 关闭按「原因签名」（`reason.name`）持久化到 SharedPreferences：`auto_record_health_banner_dismissed` → `notificationOff` / `waitingFirstCapture` / `stale`。同一原因不再打扰；原因变化（如从未开启变为超 24h 未捕获）会重新提示一次。`AutoRecordBannerStore` 的读写异常（无插件/测试环境）吞掉并退化为本次会话内隐藏。
- 不阻塞任何操作，不弹窗；`_load` 用递增序号丢弃过期结果。

### 3.4 集成点

- `profile_page.dart`：
  - 「安卓原生自动采集」`Card` 顶部插入 `const AutoRecordHealthBanner(),`（卡片内边距内，处于「安卓原生自动采集」小标题下方）。
  - 卡片首行新增 Key 为 `profile_auto_record_health_entry` 的 `ListTile`：标题「自动记账健康」，副标题「通知使用权、电池优化、自启动与最近捕获检查」，点击 push `AutoRecordGuidePage()`，`await` 返回后 `if (!mounted) return; await _refreshPermissions();` 让「通知使用权」开关行同步刷新。
- `action_page.dart`：`_buildLedger` 的 `_buildLedgerShortcuts(s),` 之后插入 `const AutoRecordHealthBanner(),`，即记账页顶部快捷区下方、内容列表上方；健康时为零高度（`SizedBox.shrink`）。

## 4. 测试与验证

| 命令（在 `app/` 下） | 结果 |
| --- | --- |
| `flutter test --no-pub test/auto_record_guide_test.dart` | **43 例全部通过**（~2s） |
| `flutter test --no-pub test/auto_record_guide_test.dart test/focus_page_test.dart` | **59 例全部通过**（43 + 16，~3s） |
| `flutter test --no-pub test/widget_test.dart` | ❌ 未能加载：编译报错在**他人并行编辑的** `lib/pages/ai_chat_page.dart:705`（`The getter 'ScrollDirection' isn't defined for the type '_AiChatPageState'`），不在本任务写入范围、未触碰；该文件在测试运行时（18:09:30）仍在被写入，属于并行改动导致的暂时失败，需由对应负责人修复后重跑应用冒烟 |
| `flutter analyze --no-pub lib/services/capture_health.dart lib/pages/auto_record_guide_page.dart test/auto_record_guide_test.dart` | 0 error / 0 warning；仅 2 条 `deprecated_member_use` info（`package:flutter/material.dart` 建议换成 `material_ui`，项目既有文件同样写法，保持一致） |
| `flutter analyze --no-pub lib/pages/profile_page.dart lib/pages/action_page.dart`（与上面合并跑） | 仅既有 `deprecated_member_use` info 与 `profile_page.dart:812–884` 的既有 `use_build_context_synchronously` info，**新增代码 0 条** |
| `cd android; .\gradlew.bat :app:compileDebugKotlin --offline` | **未能离线完成**：Gradle 报 Flutter embedding 产物（`io.flutter:*_debug:1.0.0-9512…`）与若干 `androidx.lifecycle:*:2.6.2` 未缓存，属于环境依赖缺失而非代码错误；未联网下载全量依赖（按「不跑全量耗时命令」）。Kotlin 编译需在具备 Android 工具链/缓存的机器或 CI 上复验。 |

测试覆盖：

1. `CaptureHealth.fromNative`：正常 JSON / null 时间 / Map + 字符串数值 + ISO-8601 / 缺字段默认与负计数归零 / 10 种坏载荷 → `unavailable` / `CaptureHealth.unavailable()`。
2. `CaptureHealthService`（`TestDefaultBinaryMessenger` mock channel）：`getCaptureHealth` 解析；`PlatformException`、`null`、非 JSON → `unavailable`；无 handler（等价非 Android）→ 全部安全降级；`isIgnoringBatteryOptimizations` 透传；三个跳转方法名与返回值；跳转抛异常 → `false`。
3. 纯逻辑：6 种 `overall`、`freshness` 24h 边界与未来时间、横幅原因（含电池未加白名单不触发）、年龄/时间格式化、各厂商指引、负年龄归零。
4. 页面渲染：四步齐全 + 按钮；通知未开 + 未加白名单 + 从未捕获；超 24h；未加白名单但近期有捕获；等待首捕；旧系统「无需设置」按钮禁用；不可用与 fetch 抛异常；无 `AlertDialog`；HONOR/Xiaomi 指引文案落位。
5. 交互：三个权限按钮各自只调用对应方法与第 4 步重新检测；后台期间不请求、回 `resumed` 自动刷新；`RefreshIndicator.show()`；AppBar 刷新；跳转 `false`/抛异常只出 SnackBar 且 5 秒后自动消失；320dp + 1.5× 字号滚动到底无溢出。
6. 横幅：未开启时 `BoxDecoration.color == colorScheme.primaryContainer`、方向/圆角、点按钮进入引导页；健康时不显示（电池未加白名单也不显示）；stale、等待首捕；不可用/异常不显示；关闭后持久化且原因变化后重现；回前台自动刷新；`AutoRecordBannerStore` 读写（`SharedPreferences.setMockInitialValues`）。

## 5. 真机验证清单（需荣耀/华为等真机）

1. 首次安装：我的 →「自动记账健康」应显示 1 未开启、2 未加入白名单、3 需手动确认、4 尚未捕获；整体「自动记账未开启」。
2. 点第 1 步「去设置」：跳到系统「通知使用权」列表 → 找到 LifeOS 打开 → 返回 App（不杀进程）→ 页面自动刷新为「已开启」（或若为等待首捕，总结变为「已开启，等待第一条支付通知」/「建议完成保活设置」）。
3. 点第 2 步：应出现系统「允许忽略电池优化」确认弹窗（声明了权限）或电池优化列表；允许后返回 → 状态变「已加入白名单」。可在系统设置里撤销后再试，确认列表兜底页也能到达。
4. 点第 3 步（荣耀）：应进入「应用启动管理」；在系统里将 LifeOS 设为手动管理并允许自启动/关联启动/后台活动；返回后状态仍是「需手动确认」（设计如此），以第 4 步为准。用 `adb shell dumpsys package com.lifeos.lifeos_app | findstr REQUEST_IGNORE` 可确认权限声明。其他厂商（小米/OPPO/vivo）按候选组件表逐一点击确认不崩溃；无法命中的 ROM 应落到应用详情页而不是无反应。
5. 用微信/支付宝完成一笔真实支付（或用 adb 模拟通知）→ 回到健康页/记账页 → 横幅与「已捕获」时间应更新；确认入账后再次进入健康页，`last_event_at` 不应回退为 null（水位生效）。
6. 关闭提醒：在记账页横条点 ×，杀掉 App 重开仍不显示；随后将 `last_event_at` 置为 >24h（或真机超过 24h 无捕获）应重新出现「超过 24 小时未捕获到支付通知」。
7. 回归：非 Android 主机测试 / 低版本系统（Android 6 以下无 Doze）不应误报；检查日志无 `PlatformException` 泄漏。

## 6. 风险 / 已知限制 / 后续

- **自启动无标准 API**：无法自动判定「已允许自启动」，第 3 步永远是「需手动确认」；厂商组件名随 ROM 版本变化，部分新系统（如部分 HyperOS / MagicOS / ColorOS 版本）可能不再导出这些 Activity，此时只落到应用详情页，需要用户在系统设置里手动找。这是 ROM 限制，不是崩溃。
- **厂商指引准确性**：`autostartGuidance` 基于常见路径，个别机型菜单名略有差异（例如「应用启动管理」vs「启动管理」）；文案已加「不同系统版本菜单名称可能略有不同」类兜底。
- **Android 11+ 包可见性**：已在 Manifest 用 `<queries>` 声明候选包；新增/更换厂商入口时需同步 `<queries>`。若移除 `<queries>`，`resolveActivity` 会误判不可用而直接退到应用详情页。
- **`last_event_at` 是观测水位**：并非绝对捕获时间线；极端情况下（从未打开健康页/横幅前队列即被清空）可能偏旧或为 null；详见 2.3。若产品需要严格审计，可让 Listener 入队时顺手写一个独立 key（需另行授权改动 Listener）。
- **`REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 政策**：Google Play 对该权限有审核要求；如未来上架，可只删 Manifest 中该权限，代码自动走列表兜底，无需改动 Kotlin/Dart。
- **Kotlin 未在本机完成编译验证**：离线 Gradle 缺 Flutter embedding / androidx 缓存；需在完整环境 `flutter build apk --debug` 或 CI 复验 `MainActivity.kt`。
- **测试中 `material.dart` 弃用 info**：全项目既有风格，未单独切换 `material_ui`，避免与其它页面不一致。
- 未新增「模拟通知」或「重新检测捕获」的主动测试按钮（避免越界到 Listener 范围）；验收第 5 步依赖真实支付通知。
