# widget-drift patch-request（v2.0 · 共享文件接入）

> **范围**：widget-drift 未直接修改 `app/lib/main.dart`、`app_state.dart`、任何页面、`pubspec.*`。
> 下列 diff 由 lead 决定合入。Patch A 让桌面小组件真正拿到数据并响应两个按钮；Patch B（可选）让 Drift 本地库真正开始迁移/镜像。
>
> **基线**：`app/lib/main.dart` 为 2026-12-20 23:34 读到的 227 行版本（已含 events-app 的 SSE / `_syncEventsService` / `_onLifeOsEvent` 代码）。
> **生成与校验**：在临时副本上改写后用 `git diff --no-index` 生成；在仓库外临时目录依次执行 `git apply -p1 --verbose patch_a.diff`、`patch_b.diff` 均输出 `Applied patch app/lib/main.dart cleanly.`；对 A+B 合并后的 `main.dart` 变体执行 `flutter analyze --no-pub` → 仅剩 baseline 已有的 `package:flutter/material.dart` deprecated info，**0 error / 0 warning**（变体含相对 import，故临时放在 `app/lib/` 下分析后已删除）。真实 `main.dart` 未被改动。

---

## 1. Patch A（必需）：小组件快照同步 + 深链路由 + 生命周期

改了什么：

| 位置 | 改动 | 作用 |
|---|---|---|
| import | `services/widget_service.dart` | 引入 `WidgetService` / `WidgetLaunchAction` |
| 字段 | `StreamSubscription<WidgetLaunchAction>? _widgetActionSub;` | 订阅前台点击流 |
| `initState` | `registerBackgroundRefresh()` + `launchActions.listen(_onWidgetLaunchAction)` | 注册 home_widget 后台刷新回调（平台不支持时返回 false，不抛）；热启动点击 → 路由 |
| `initState` `.then` | `syncFromState(_state)` + `_handleWidgetInitialLaunch()` | 启动初始化后推一次快照；处理冷启动深链 |
| `didChangeAppLifecycleState(resumed)` | `syncFromState(_state)` | 回前台补推（系统清理/后台刷新失败兜底） |
| `dispose` | 取消 `_widgetActionSub` | 防泄漏 |
| 新方法 | `_handleWidgetInitialLaunch` / `_onWidgetLaunchAction` | 冷启动等首帧再路由；`addTransaction` → 切到 `_index = 1`（行动记账 / `ActionPage`）；`universalScan` → 占位 SnackBar |

```diff
diff --git a/app/lib/main.dart b/app/lib/main.dart
--- a/app/lib/main.dart
+++ b/app/lib/main.dart
@@ -10,6 +10,7 @@ import 'services/app_state.dart';
 import 'services/events_service.dart';
 import 'services/kitchen_feature_flag.dart';
 import 'services/shared_text_inbox_watcher.dart';
+import 'services/widget_service.dart';
 import 'theme/app_theme.dart';
 import 'theme/tokens.dart';
 import 'widgets/app_drawer.dart';
@@ -40,6 +41,9 @@ class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {
   StreamSubscription<LifeOsEvent>? _eventSub;
   String _eventsConfigKey = '';
 
+  /// v2.0（widget-drift）：桌面小组件点击流（记一笔 / 拍一拍）。
+  StreamSubscription<WidgetLaunchAction>? _widgetActionSub;
+
   @override
   void initState() {
     super.initState();
@@ -48,9 +52,16 @@ class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {
       onSaved: (_) => _showSharedSavedHint(),
     )..attach();
     _state.addListener(_syncEventsService);
+    // v2.0（widget-drift）：注册小组件后台刷新回调（平台不支持时静默返回 false），并监听前台点击深链。
+    unawaited(WidgetService.instance.registerBackgroundRefresh());
+    _widgetActionSub =
+        WidgetService.instance.launchActions.listen(_onWidgetLaunchAction);
     _state.init().then((_) {
       _shareWatcher.consumeNow();
       _syncEventsService();
+      // v2.0（widget-drift）：首帧后把 AppState 快照推给桌面小组件；冷启动点击深链单独处理。
+      unawaited(WidgetService.instance.syncFromState(_state));
+      unawaited(_handleWidgetInitialLaunch());
     });
     // 批次 0.8：启动时读取本地厨房显示开关（失败时内部回退默认开启，不阻塞启动）。
     KitchenFeatureFlag.instance.ensureLoaded();
@@ -95,6 +106,36 @@ class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {
     if (state == AppLifecycleState.resumed) {
       unawaited(_state.pollPermVersionsIfDue(force: true));
       _syncEventsService();
+      // v2.0（widget-drift）：回到前台补推一次小组件快照（后台刷新失败/系统清理后的兜底）。
+      unawaited(WidgetService.instance.syncFromState(_state));
+    }
+  }
+
+  /// v2.0（widget-drift）：冷启动读取小组件深链；等首帧挂载 Scaffold 后再路由/弹提示。
+  Future<void> _handleWidgetInitialLaunch() async {
+    final action = await WidgetService.instance.handleInitialLaunch();
+    if (action == WidgetLaunchAction.none) return;
+    await WidgetsBinding.instance.endOfFrame;
+    if (!mounted) return;
+    _onWidgetLaunchAction(action);
+  }
+
+  /// v2.0（widget-drift）：小组件深链 → 记一笔（切到「行动记账」tab）/ 拍一拍（占位提示）。
+  /// 待 UniversalScanPage 落地后，把 universalScan 分支改为 pushNamed('universal_scan')。
+  void _onWidgetLaunchAction(WidgetLaunchAction action) {
+    if (!mounted) return;
+    switch (action) {
+      case WidgetLaunchAction.addTransaction:
+        setState(() => _index = 1);
+      case WidgetLaunchAction.universalScan:
+        final ctx = _scaffoldKey.currentContext;
+        if (ctx != null) {
+          ScaffoldMessenger.of(ctx).showSnackBar(
+            const SnackBar(content: Text('万能拍一拍即将开放')),
+          );
+        }
+      case WidgetLaunchAction.none:
+        break;
     }
   }
 
@@ -109,6 +150,8 @@ class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {
     _permPollTimer?.cancel();
     WidgetsBinding.instance.removeObserver(this);
     _state.removeListener(_syncEventsService);
+    unawaited(_widgetActionSub?.cancel());
+    _widgetActionSub = null;
     unawaited(_eventSub?.cancel());
     _eventSub = null;
     _eventsService?.dispose();
```

**说明**

- **为什么用 `_scaffoldKey.currentContext` 弹 SnackBar**：`_LifeOsAppState.context` 位于 `MaterialApp` 之上，拿不到 `ScaffoldMessenger`；`_scaffoldKey` 挂在 `MaterialApp.home` 的 `Scaffold` 上，其 `currentContext` 在 `ScaffoldMessenger` 之下。文案与 `home_view.dart` 现有 `_handleUniversalScan` 占位一致：`万能拍一拍即将开放`。
- **冷启动**：`HomeWidget.initiallyLaunchedFromHomeWidget()` 消费启动 Intent（只消费一次）；`await WidgetsBinding.instance.endOfFrame` 保证 `Scaffold` 已挂载；此时 `_state.init()` 已完成，若 `addTransaction` 仅 `setState(_index = 1)` 不依赖首帧。后台/测试环境无插件时 `handleInitialLaunch()` 返回 `none`（内部捕获异常）。
- **热启动**：`HomeWidget.widgetClicked` 由插件在 `onNewIntent` 时投递；`launchActions` 已容错（非 `lifeos://` 链接 / 异常事件忽略）。若原生 `MainActivity` 不是 `FlutterActivity` 会收不到 `onNewIntent`——本项目 `MainActivity : FlutterActivity()`，无需改 `MainActivity.kt`。
- **「拍一拍」占位**：当前仓库不存在 `UniversalScanPage`，`main.dart` 也没有 `routes/onGenerateRoute`。等该页落地后：在 `MaterialApp` 加 `routes: {'universal_scan': (_) => const UniversalScanPage()}`，并把 `universalScan` 分支改为 `Navigator.of(ctx).pushNamed('universal_scan')`（或从 `TodayPage(onUniversalScan: ...)` 注入同一回调）。
- `syncFromState` / `registerBackgroundRefresh` / `handleInitialLaunch` 均不抛异常，`unawaited` 安全；`launchActions` 仅转发经 `parseWidgetLaunchUri` 过滤后的动作。
- 点「记一笔」→ `WidgetLaunchAction.addTransaction` → 切到「行动记账」tab（`ActionPage`，`_index == 1`，与底部导航顺序一致）。若后续 ActionPage 支持「直接打开记一笔弹层」参数，可在此处追加。

---

## 2. Patch B（可选，建议合入）：Drift 首次迁移 + 增量镜像

**在 Patch A 之上应用**（hunk 里包含 A 新增的注释/字段作为上下文）。只动 `main.dart`，**不需要改 `app_state.dart`**：

- 启动后调用 `LocalDatabase.migrateFromLegacy(prefs)`：首次启动把旧 `cache_transactions` / `cache_messages` / `cache_trips` 迁入 drift；失败已在内部回滚 + 写 `local_db_degraded_v1`，这里只 `debugPrint`。
- 给 `_state` 增加一个监听器：仅当 **已配置服务器 && `lastSyncTime != null`（至少完成过一次同步）** 且「同步时间 / 三个列表长度」变化时，节流 2 秒镜像：`syncTransactions/syncFamilyMessages/syncTrips(..., softDeleteMissing: true)`。未登录/未同步/同步中不写库，避免空列表误软删。

```diff
diff --git a/app/lib/main.dart b/app/lib/main.dart
--- a/app/lib/main.dart
+++ b/app/lib/main.dart
@@ -2,6 +2,7 @@ import 'dart:async';
 
 import 'package:flutter/material.dart';
 import 'package:flutter_localizations/flutter_localizations.dart';
+import 'package:shared_preferences/shared_preferences.dart';
 import 'pages/action_page.dart';
 import 'pages/family_page.dart';
 import 'pages/profile_page.dart';
@@ -9,6 +10,7 @@ import 'pages/today_page.dart';
 import 'services/app_state.dart';
 import 'services/events_service.dart';
 import 'services/kitchen_feature_flag.dart';
+import 'services/local_db.dart';
 import 'services/shared_text_inbox_watcher.dart';
 import 'services/widget_service.dart';
 import 'theme/app_theme.dart';
@@ -44,6 +46,10 @@ class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {
   /// v2.0（widget-drift）：桌面小组件点击流（记一笔 / 拍一拍）。
   StreamSubscription<WidgetLaunchAction>? _widgetActionSub;
 
+  /// v2.0（widget-drift）：Drift 本地库增量镜像的节流状态。
+  bool _localDbMirrorScheduled = false;
+  String _localDbMirroredKey = '';
+
   @override
   void initState() {
     super.initState();
@@ -52,6 +58,7 @@ class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {
       onSaved: (_) => _showSharedSavedHint(),
     )..attach();
     _state.addListener(_syncEventsService);
+    _state.addListener(_scheduleLocalDbMirror);
     // v2.0（widget-drift）：注册小组件后台刷新回调（平台不支持时静默返回 false），并监听前台点击深链。
     unawaited(WidgetService.instance.registerBackgroundRefresh());
     _widgetActionSub =
@@ -62,6 +69,7 @@ class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {
       // v2.0（widget-drift）：首帧后把 AppState 快照推给桌面小组件；冷启动点击深链单独处理。
       unawaited(WidgetService.instance.syncFromState(_state));
       unawaited(_handleWidgetInitialLaunch());
+      unawaited(_prepareLocalDatabase());
     });
     // 批次 0.8：启动时读取本地厨房显示开关（失败时内部回退默认开启，不阻塞启动）。
     KitchenFeatureFlag.instance.ensureLoaded();
@@ -101,6 +109,50 @@ class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {
     }
   }
 
+  /// v2.0（widget-drift）：首次启动把旧 SharedPreferences 缓存迁入 Drift 本地库。
+  /// migrateFromLegacy 内部失败即回滚并写降级标记（旧缓存保留），这里只记日志。
+  Future<void> _prepareLocalDatabase() async {
+    try {
+      final prefs = await SharedPreferences.getInstance();
+      final result = await LocalDatabase.migrateFromLegacy(prefs);
+      if (!result.ok) {
+        debugPrint('[LocalDB] 迁移未完成，继续使用 SharedPreferences：${result.reason}');
+      } else if (!result.skipped) {
+        debugPrint('[LocalDB] 旧缓存已迁入本地库：${result.counts}');
+      }
+    } catch (e) {
+      debugPrint('[LocalDB] 迁移异常（忽略，继续使用 SharedPreferences）：$e');
+    }
+  }
+
+  /// v2.0（widget-drift）：仅在已配置服务器、完成过一次同步且关键列表变化时，节流 2 秒后镜像。
+  void _scheduleLocalDbMirror() {
+    if (!mounted || _localDbMirrorScheduled) return;
+    if (!_state.isConfigured || _state.lastSyncTime == null) return;
+    final key = '${_state.lastSyncTime}|${_state.transactions.length}|'
+        '${_state.messages.length}|${_state.trips.length}';
+    if (key == _localDbMirroredKey) return;
+    _localDbMirrorScheduled = true;
+    Future<void>.delayed(const Duration(seconds: 2), () async {
+      _localDbMirrorScheduled = false;
+      await _mirrorStateToLocalDb(key);
+    });
+  }
+
+  Future<void> _mirrorStateToLocalDb(String key) async {
+    if (!mounted || !_state.isConfigured || _state.lastSyncTime == null) return;
+    try {
+      final db = await LocalDatabase.open();
+      await db.syncTransactions(_state.transactions, softDeleteMissing: true);
+      await db.syncFamilyMessages(_state.messages, softDeleteMissing: true);
+      await db.syncTrips(_state.trips, softDeleteMissing: true);
+      _localDbMirroredKey = key;
+    } catch (e) {
+      // 本地库不可用（如 sqlite 动态库缺失）不影响 App：继续用 SharedPreferences 缓存。
+      debugPrint('[LocalDB] 增量镜像失败（忽略）：$e');
+    }
+  }
+
   @override
   void didChangeAppLifecycleState(AppLifecycleState state) {
     if (state == AppLifecycleState.resumed) {
@@ -150,6 +202,7 @@ class _LifeOsAppState extends State<LifeOsApp> with WidgetsBindingObserver {
     _permPollTimer?.cancel();
     WidgetsBinding.instance.removeObserver(this);
     _state.removeListener(_syncEventsService);
+    _state.removeListener(_scheduleLocalDbMirror);
     unawaited(_widgetActionSub?.cancel());
     _widgetActionSub = null;
     unawaited(_eventSub?.cancel());
```

**说明**

- `MigrationResult` 字段：`ok / skipped / fallback / reason / counts / migratedTransactions / migratedFamilyMessages / migratedTrips`（**是 `skipped`，不是 `skip`**）。
- `LocalDatabase.open()` 首次调用自动建表/迁移，之后返回单例；若 sqlite 动态库不可用会抛错，被 `try/catch` 吞掉并 `debugPrint`，App 继续走 SharedPreferences。
- `syncTransactions/syncFamilyMessages/syncTrips` 为按 `id` 幂等 upsert + 可选软删；`softDeleteMissing: true` 只把「库里有、当前列表没有」的行写 `deleted_at`（不物理删），且仅在 `isConfigured && lastSyncTime != null` 时才会调用。
- 镜像失败不会更新 `_localDbMirroredKey`，下一轮状态变化会重试。
- 若 lead 更愿意把镜像放进 `AppState`（由 events-app 在同步成功后调用），可**只合 Patch A**，改用 §3 的片段；两者不要同时接（都幂等，但会重复写库）。

---

## 3. 备选接入点：`app_state.dart` 内（不提供 diff）

`app_state.dart` 正由 events-app 并发修改，基于当前文本的 diff 会漂移，故只给锚点与片段。

**(1) `AppState.init()`** — 当前 L269 `_loadCache(prefs);` 之后、L270 `try { await _ensureChatQueue(); }` 之前插入（文件顶部加 `import 'local_db.dart';`）：

```dart
    // v2.0 Drift：旧缓存迁移（失败内部回滚 + 降级标记；这里 try/catch 兜底，不阻塞启动）。
    try {
      final migration = await LocalDatabase.migrateFromLegacy(prefs);
      if (!migration.ok) {
        debugPrint('[LocalDB] 迁移失败，继续使用 SharedPreferences：${migration.reason}');
      }
    } catch (e) {
      debugPrint('[LocalDB] 迁移异常（忽略）：$e');
    }
```

**(2) 服务端同步成功后**（例如 `syncAll()` 末尾 / 各 `refresh*` 落库后，列表已刷新且 `lastSyncTime` 已写入；文件顶部加 `import 'local_db.dart';`）：

```dart
    // v2.0 Drift：服务端刷新成功后镜像到本地库（失败不影响主流程）。
    try {
      final db = await LocalDatabase.open();
      await db.syncTransactions(transactions, softDeleteMissing: true);
      await db.syncFamilyMessages(messages, softDeleteMissing: true);
      await db.syncTrips(trips, softDeleteMissing: true);
    } catch (e) {
      debugPrint('[LocalDB] 增量镜像失败（忽略）：$e');
    }
```

> 注意：`AppState` 的字段为 `List<Map<String, dynamic>> transactions`（L88）、`messages`（L95，家庭消息来自 `cache_messages`）、`trips`（L92）；`lastSyncTime` 为 `String?`（L162）；`isConfigured`（L205）。`flutter test` 里若 `AppState.init()` 被调用且没有 mock `SharedPreferences`，`migrateFromLegacy` 不会到达（`getInstance()` 先抛），有 mock 时 `LocalDatabase.open()` 因缺插件路径会抛错并被 catch，行为安全。

---

## 4. 后续（不阻塞本次合入）

1. **`'universal_scan'` 路由**：`UniversalScanPage` 尚未存在；落地后在 `main.dart` 增加路由并替换 `universalScan` 分支的占位 SnackBar（见 §1 说明）。
2. **可选：把 `TodayPage(onUniversalScan: ...)` 也接到同一路由**（`TodayPage` 已暴露 `onUniversalScan` 可选回调，当前 main 未传；属 home-redo 范围，本次未改）。
3. **可选：小组件 `previewImage`**（`res/drawable/widget_preview.png`），当前 `lifeos_widget_info.xml` 未配置预览图，桌面选择器会使用 `initialLayout` 渲染缩略预览。
4. **真机验证清单**见 `docs/v18/widget-drift.md` §6（构建 APK、桌面添加 4×2、两按钮冷/热启动、后台刷新回调、sqlite 文件落盘与迁移标记）。
