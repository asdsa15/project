# widget-drift · v2.0 Android 桌面小组件 + Drift 离线表渐进迁移

> 方案 §5.3 / §6 T22 / §7 Batch 7；`docs/v18/CONTRACT.md` §0、§3。
> 范围：仅新增文件 + `AndroidManifest.xml` 最小增量；**未改** `app_state.dart` / `main.dart` / `api_client.dart` / `pubspec.*` / `home/*` / 任何页面。需要 lead 合入的共享文件改动见 `docs/v18/patch-requests/widget-drift.md`。

## 1. 结论速览

| 项 | 状态 |
| --- | --- |
| A. 桌面小组件（4×2「LifeOS 今日」）Dart 快照 + 推送 + 深链解析 | ✅ `app/lib/services/widget_service.dart` |
| A. Android 原生 Provider / 布局 / 资源 / Manifest receiver | ✅ 已写并做 XML 合法性 + 资源引用交叉校验；Kotlin 编译由 lead 的 `flutter build apk` 验证 |
| B. Drift 本地库 + 首次启动迁移 + 增量 upsert/diff/软删 | ✅ `app/lib/services/local_db.dart`（drift 2.36.0 `NativeDatabase`） |
| 测试 | ✅ `widget_service_v18_test.dart` 19 例全过；`local_db_v18_test.dart` 28 例全过（真实 SQLite `NativeDatabase.memory()`） |
| `flutter analyze`（4 个新增 Dart 文件） | ✅ `No issues found!`（0 error / 0 warning / 0 info） |
| `main.dart` / `app_state.dart` 接入 | ⏳ 未直接改（并发保护），精确 diff 在 `docs/v18/patch-requests/widget-drift.md`，lead 按需合入即可生效 |

## 2. 文件清单

### 2.1 新增 Dart（独占写范围）

| 文件 | 说明 |
| --- | --- |
| `app/lib/services/widget_service.dart` | 纯函数快照构建（复用 `HomeDashboardData.fromState` / `home_dashboard_model.dart` 的公开接口，不依赖 BuildContext）+ 可注入 `WidgetBridge` + `WidgetService`（`buildSnapshot` / `syncFromState` / `syncSnapshot` / `buildSnapshotFromCache` / `refreshFromCache` / `registerBackgroundRefresh` / `handleInitialLaunch` / `launchActions` / `actionFromUri`） |
| `app/lib/services/local_db.dart` | drift `GeneratedDatabase` 子类 `LocalDatabase`（三张表 + `local_meta`）、`LocalDatabase.open({path, executor})`、`migrateFromLegacy(prefs, {database, force})`、`verifyMigration`、`upsertTransactions` / `upsertFamilyMessages` / `upsertTrips`、`sync*`（diff + 软删缺失行）、`softDelete*`、`counts`、`searchTransactions`、`readAll`、`readLegacySnapshot`、`close` / `dispose` / `closeInstance` |

### 2.2 新增测试

| 文件 | 用例数 | 说明 |
| --- | --- | --- |
| `app/test/widget_service_v18_test.dart` | 19 | fake `WidgetBridge` 注入，不依赖 MethodChannel；真实 `AppState()` 的接线冒烟；真实 `HomeWidgetBridge` 在无平台时优雅降级 |
| `app/test/local_db_v18_test.dart` | 28 | 真实 SQLite 内存库（`NativeDatabase.memory()`）跑完整建表/迁移/upsert SQL；另含失败注入（校验篡改 / 缺行 / 数量不符）与回退、损坏 JSON、非法值、幂等 |

### 2.3 新增 / 修改 Android 原生文件

| 文件 | 动作 | 说明 |
| --- | --- | --- |
| `app/android/app/src/main/kotlin/com/lifeos/lifeos_app/LifeOsWidgetProvider.kt` | 新增 | `AppWidgetProvider`，`onUpdate` 读取 `HomeWidgetPreferences` 并用 `RemoteViews` 渲染；`onEnabled/onDisabled/onReceive` 标准实现；两个按钮用 `HomeWidgetLaunchIntent.getActivity` 分别带 `lifeos://add_transaction` / `lifeos://universal_scan` |
| `app/android/app/src/main/res/layout/lifeos_widget_4x2.xml` | 新增 | 4×2 布局：仅 `LinearLayout` / `TextView` / `ProgressBar`（RemoteViews 白名单）；暖米白圆角底 + 陶土色主按钮 + 玻璃拟态胶囊角标 |
| `app/android/app/src/main/res/xml/lifeos_widget_info.xml` | 新增 | `minWidth=250dp`、`minHeight=110dp`、`targetCellWidth=4`、`targetCellHeight=2`、`updatePeriodMillis=0`、`resizeMode=horizontal\|vertical`、`widgetCategory=home_screen`、`description` + `previewLayout`（API 31+ 生效，低版本忽略） |
| `app/android/app/src/main/res/values/widget_colors.xml` | 新增 | DS2.0 tokens 近似色：`widget_bg #F7F6F2`、`widget_primary #B8623F`、`widget_sage #6B927A`、`widget_danger #C25B52`、`widget_track #EFECE5`、`widget_text_primary #2B2622`、`widget_text_secondary #7A716A` 等（全部 `widget_*` 前缀，独立文件，不与主题 colors 冲突） |
| `app/android/app/src/main/res/values/widget_strings.xml` | 新增 | 全部 `widget_*` 文案（独立文件，避免与其他代理的 `strings.xml` 冲突） |
| `app/android/app/src/main/res/drawable/widget_*.xml` | 新增 9 个 | `widget_bg`、`widget_button_primary`、`widget_button_secondary`、`widget_pill_primary`、`widget_pill_clear`、`widget_progress_bar`（layer-list 轨道+clip）、`widget_ic_add` / `widget_ic_scan`（vector，12dp） |
| `app/android/app/src/main/AndroidManifest.xml` | 最小修改 | 见 §3.4；**未改** `MainActivity.kt`（`home_widget` 插件在 `ActivityAware` 中自动处理 `onNewIntent` / 冷启动 intent，无需原生改动） |

> 注：`widget_ic_add` / `widget_ic_scan` 共 2 个 vector，加 6 个 shape + 1 个 layer-list = 9 个 drawable；根目录另有 `app/lib/services/`、`app/test/`、`docs/v18/widget-drift.md`、`docs/v18/patch-requests/widget-drift.md`。

## 3. 桌面小组件（A）

### 3.1 快照数据契约（`WidgetKeys` ↔ `LifeOsWidgetProvider` 常量 ↔ `HomeWidgetPreferences` key）

`home_widget 0.11.0` Android 实测：`HomeWidget.saveWidgetData(id, value)` 写入 `context.getSharedPreferences("HomeWidgetPreferences", MODE_PRIVATE)`（源码 `HomeWidgetPlugin.kt`：`internal const val PREFERENCES = "HomeWidgetPreferences"`，`saveWidgetData` 按 Dart 值类型 `putBoolean/putString/putInt/putLong`，**key 就是原始 id，无前缀**）。Provider 直接读同一文件，不依赖任何额外 channel。

| key | 类型 | 含义 / 示例 |
| --- | --- | --- |
| `lifeos_widget_has_data` | bool | 是否有快照；`false` 时原生显示「打开 LifeOS 记录今天」并隐藏其余区块 |
| `lifeos_widget_schedule_count` | int | 今日安排条数（0..2） |
| `lifeos_widget_schedule_1_time` / `_1_title` | String | 第 1 条：`09:15` / `项目周会 对齐迭代进度`（标题按 Unicode 码点截断到 14 runes，超出保留 13 + `…`；空白折叠为单空格） |
| `lifeos_widget_schedule_2_time` / `_2_title` | String | 第 2 条（同上）；无第 2 条时原生隐藏该行 |
| `lifeos_widget_budget_available` | bool | 本月是否设了预算（false 时原生隐藏预算块） |
| `lifeos_widget_budget_remaining` | String | 剩余金额文本 `¥1,950.00`（超支为负 `¥-20.00`） |
| `lifeos_widget_budget_total` | String | 总预算文本 `¥3,000.00` |
| `lifeos_widget_budget_progress` | int | 进度条 0..100（`(usedRatio*100).round()`，超支封顶 100） |
| `lifeos_widget_budget_used_percent` | int | 已用百分比（可 >100 表示超支），如 `35` / `120` |
| `lifeos_widget_budget_over` | bool | 是否超支（原生把百分比文案改为「已超支 120%」并染成 `#C25B52`） |
| `lifeos_widget_reconcile_badge` | int | 待核对件数（按 `owner_id` 过滤，跨月未核对也计入；0 = 已清） |
| `lifeos_widget_reconcile_text` | String | `3 笔待核对` / `已清`；`badge>0` 陶土色胶囊，`0` 鼠尾草绿「已清」胶囊 |
| `lifeos_widget_updated_at` | String | ISO8601 时间戳（`DateTime.toIso8601String()`，后台重建快照时可作数据新鲜度判断） |
| `lifeos_widget_updated_at_label` | String | 展示用更新时间（如 `12-20 23:15 更新`），原生放标题行右侧 |
| `lifeos_widget_owner_id` | String | 当前成员 id（后台 isolate 重建快照时按 owner 过滤预算/待核对） |

写入完成后调用 `updateWidget(name: 'LifeOsWidgetProvider', androidName: 'LifeOsWidgetProvider', qualifiedAndroidName: 'com.lifeos.lifeos_app.LifeOsWidgetProvider')` —— `home_widget 0.11.0` 的 `UpdateWidget` 支持 `qualifiedAndroidName` 且优先使用；同时带上 `androidName` 兼容旧路径。随后插件发 `ACTION_APPWIDGET_UPDATE` 广播触发 `LifeOsWidgetProvider.onUpdate`。

口径完全复用 home-redo 的新接口：`HomeDashboardData.fromState(state, now: now, holidays: holidays)` → `budgetUsedRatio` / `budgetUsedPercent` / `budgetRemaining` / `budgetOver` / `monthBudget` / `pendingCount` / `schedule`（前 2 条：`time` + `title`），`WidgetSnapshot` 不持有 `BuildContext`，`buildSnapshot` 可直接对 `AppState` 或任何满足这些字段的 fake 调用。`AppState.kCnHolidays` 透传保证节假日安排口径一致；`reconcileBadge` 取首页同源的 `dashboard.pendingCount ?? state.pendingReconcileCount`（见源码 `buildSnapshot`）。

### 3.2 刷新时机

1. **前台**：`WidgetService.instance.syncFromState(state)`（永不抛异常，失败返回 `WidgetSyncResult.failed` 并 `debugPrint`；可放心 `unawaited`）。建议调用点（patch-request 已给 diff）：
   - `_state.init()` 完成后（首屏可用数据）；
   - `AppState` 缓存写盘 `_saveCache()` 之后（记账/刷新/对账后自动更新，等 events-app 的 app_state 改动落定后由 lead 决定加一行）；
   - `AppLifecycleState.resumed`（回到前台补一次）。
2. **后台（可选）**：`WidgetService.instance.registerBackgroundRefresh()` → `HomeWidget.registerInteractivityCallback(lifeOsWidgetBackgroundCallback)`；后台回调 `refreshFromCache()` 读 `cache_transactions/cache_messages/...` + `lifeos_widget_owner_id` 重建快照并推送。平台不支持（如测试环境 / 旧插件）返回 `false`，不影响前台同步。Manifest 已声明 `HomeWidgetBackgroundReceiver`（`exported=false`）。
3. **原生重绘**：`updatePeriodMillis=0`，不自刷新；仅 Flutter 推送触发 `updateWidget` 广播，或系统事件（桌面重建、开机、包更新、调整尺寸）由系统派发 `APPWIDGET_UPDATE` 时按 `HomeWidgetPreferences` 最新快照重绘。

### 3.3 点击入口与深链

- 原生：`HomeWidgetLaunchIntent.getActivity(context, MainActivity::class.java, Uri.parse(...))`（插件 `HomeWidgetIntent.kt`，action = `es.antonborri.home_widget.action.LAUNCH`，已内含 `FLAG_UPDATE_CURRENT | FLAG_IMMUTABLE` 与 API 34/35 后台启动兼容选项）。两个按钮 data 不同 → PendingIntent 身份不同，不会互相覆盖。
  - 「记一笔」`widget_action_add` → `lifeos://add_transaction` → Dart `WidgetLaunchAction.addTransaction` → main 切到 `_index = 1`（`ActionPage` 行动记账/记一笔所在 tab）。
  - 「拍一拍」`widget_action_scan` → `lifeos://universal_scan` → `WidgetLaunchAction.universalScan` → **占位**：`UniversalScanPage` 目前不存在，`TodayPage.onUniversalScan` 也未注入；patch-request 在 main 用与首页一致的占位 `SnackBar('万能拍一拍即将开放')`，待扫描页落地后替换为 `'universal_scan'` 路由 / 页面 push。
- Dart：`WidgetService.instance.handleInitialLaunch()`（冷启动，`HomeWidget.initiallyLaunchedFromHomeWidget()`）+ `WidgetService.instance.launchActions`（热启动 `HomeWidget.widgetClicked` 流，已过滤 `none`）。`actionFromUri` 兼容 `lifeos://add_transaction`、`lifeos://universal_scan`、`lifeos://widget?action=...`、`lifeos:///add_transaction`，非 `lifeos` scheme 返回 `none`。
- `MainActivity` 无需改：`home_widget` 的 `ActivityAware` 自动绑定 `addOnNewIntentListener` 并处理首个 intent；manifest 只给 MainActivity 补了 `LAUNCH` action + `lifeos` scheme 的 intent-filter 让隐式 intent 可解析到它。

### 3.4 `AndroidManifest.xml` 改动（最小，已应用）

```xml
<!-- 1) <activity android:name=".MainActivity"> 内、SEND intent-filter 之后新增 -->
<intent-filter>
    <action android:name="es.antonborri.home_widget.action.LAUNCH"/>
    <category android:name="android.intent.category.DEFAULT"/>
    <data android:scheme="lifeos"/>
</intent-filter>

<!-- 2) </activity> 之后新增 -->
<receiver
    android:name=".LifeOsWidgetProvider"
    android:exported="true"
    android:label="@string/widget_label">
    <intent-filter>
        <action android:name="android.appwidget.action.APPWIDGET_UPDATE"/>
    </intent-filter>
    <meta-data
        android:name="android.appwidget.provider"
        android:resource="@xml/lifeos_widget_info"/>
</receiver>
<receiver
    android:name="es.antonborri.home_widget.HomeWidgetBackgroundReceiver"
    android:exported="false">
    <intent-filter>
        <action android:name="es.antonborri.home_widget.action.BACKGROUND"/>
    </intent-filter>
</receiver>
```

> `home_widget 0.11.0` 的插件自身 manifest 只有 `<manifest package="es.antonborri.home_widget" />`，receiver 必须由 App 声明；`HomeWidgetBackgroundReceiver` 用显式 intent 启动，`exported=false` 安全。
> 包名 / namespace：`com.lifeos.lifeos_app`（`app/build.gradle.kts` 的 `namespace`），Provider 解析为 `com.lifeos.lifeos_app.LifeOsWidgetProvider`，与 `qualifiedAndroidName` 一致。`compileSdk/targetSdk` 用 `flutter.\*` 默认值；home_widget 0.11.0 要求 `minSdkVersion 23`（合并 manifest 后生效，`ContextCompat` 等不需要）。

### 3.5 原生渲染逻辑（`LifeOsWidgetProvider.kt`）

- `onUpdate` → `context.getSharedPreferences("HomeWidgetPreferences", MODE_PRIVATE)` → 对每个 `appWidgetId` `updateAppWidget(buildRemoteViews(context, prefs))`。
- `buildRemoteViews`：
  - 先给两个按钮挂 `PendingIntent`（无数据也可点）；
  - `has_data=false`：隐藏两条安排/预算块/角标，显示「打开 LifeOS 记录今天」，更新时间显示 `updated_at_label`（空则「尚未同步」）；
  - `has_data=true`：按 `schedule_count` + 标题非空逐行显示时间/标题（`singleLine + ellipsize=end`）；无安排显示「今天还没有安排」；
  - `budget_available=true`：`widget_budget_summary` = `本月预算 · 剩余 ¥1,950.00 / 总 ¥3,000.00`；`widget_budget_percent` = `35% 已用` 或超支时 `已超支 120%`（`setInt("setTextColor")` 染 `#C25B52`）；`setProgressBar(R.id.widget_budget_bar, 100, progress, false)` 驱动 6dp 陶土进度条；
  - 角标：`widget_reconcile_text`，`setInt("setBackgroundResource", pill_primary | pill_clear)` 切陶土 / 鼠尾草胶囊。
- 读取全部经类型安全扩展（`readString/readBoolean/readInt` 容错 String↔Number↔Boolean 漂移；`SharedPreferences.getBoolean` 类型不符会抛 `ClassCastException`，已规避）；缺失/非法值回退默认，不崩。
- `onEnabled` / `onDisabled` / `onReceive`：标准 `super` 实现（无定时任务/无后台资源需释放）。
- 无额外三方依赖：仅 `androidx` 不需要（颜色用 `Color.parseColor` 常量，与 `widget_colors.xml` 同值），Provider 只 import Android framework + `es.antonborri.home_widget.HomeWidgetLaunchIntent`。

### 3.6 布局要点（`lifeos_widget_4x2.xml`）

- 根 `LinearLayout(vertical)`，`@drawable/widget_bg`（`#F7F6F2` 圆角 20dp），padding 14/8dp；只使用 RemoteViews 白名单控件（`LinearLayout`、`TextView`、`ProgressBar`）。
- 标题行：陶土圆点 `●` + **LifeOS 今日**（13sp bold）+ 更新时间（10sp 右对齐、weight=1 挤压）+ 待核对胶囊（10sp 白字、`@drawable/widget_pill_primary`）。
- 主体：两条安排行（时间 12sp 陶土 medium + 标题 12sp `#2B2622` 单行省略）→「今天还没有安排」占位 → 预算块（摘要 11sp + 百分比 11sp + `ProgressBar` 6dp 高、`progressDrawable=@drawable/widget_progress_bar`、`progressTint=widget_primary`、`progressBackgroundTint=widget_track`）→ 空态引导。
- 底部：两个等高 24dp 胶囊按钮 —— 「＋ 记一笔」陶土实心白字 + `widget_ic_add` vector；「拍一拍」浅陶土底描边 + 陶土字 + `widget_ic_scan` vector。
- 所有 id 均为 `widget_*` 前缀，`R.id.*` / `R.string.*` / `R.color.*` / `R.drawable.*` / `R.layout.*` 引用已用脚本交叉校验存在（§6）。

## 4. Drift 渐进迁移（B）

### 4.1 依赖与版本（读自 `app/pubspec.lock`，未改 `pubspec.*`）

- `drift 2.36.0`（`drift/native.dart`：`NativeDatabase`、`NativeDatabase.memory()`、`NativeDatabase.createInBackground(File)`；`QueryExecutor` 可注入）
- `sqlite3_flutter_libs`（随 pubspec 已加，运行时提供 libsqlite3；`flutter test` 在 Windows 上 `NativeDatabase.memory()` 实测可用 —— 28 例真实 SQL 测试全过，无需 fake executor 降级）
- 未使用 `build_runner` / `drift_dev`：`GeneratedDatabase` 子类 + `customStatement` / `customSelect` / `customInsert` 运行时 SQL，无生成代码依赖。

### 4.2 表结构（`local_db.dart` §`_kSchemaStatements`）

`transactions`（主键 `id TEXT`）：
`id, owner_id, amount REAL, type, category, trip_id, source, dedup_hash, confirm_status, note, split_json, kind, counterparty, related_txn_no, is_shared INTEGER, occurred_at, created_at, updated_at, deleted_at, raw_json` —— 覆盖 App 现有 JSON 字段（`id/owner_id/amount/type/category/occurred_at/note/...`），未识别的字段完整保留在 `raw_json`（原始 JSON 文本），迁移后不丢信息。

`family_messages`（主键 `id TEXT`）：
`id, owner_id, author_name, content, image_url, is_pinned INTEGER, seq INTEGER, pinned_by, pinned_at, edited_at, reply_to_id, mentions_json, linked_entity_type, linked_entity_id, created_at, updated_at, deleted_at, raw_json`。

`trips`（主键 `id TEXT`）：
`id, owner_id, city_name, province, country, lat REAL, lng REAL, start_date, end_date, notes, photo_urls_json, visibility, rev INTEGER, companion_ids_json, created_at, updated_at, deleted_at, raw_json`。

`local_meta`：`key TEXT PRIMARY KEY, value TEXT`（迁移标记 `legacy_migrated_v1='1'`、行数、校验摘要等）。

索引：`idx_transactions_owner_occurred(owner_id, occurred_at)`、`idx_transactions_deleted(deleted_at)`、`idx_family_messages_created(created_at)`、`idx_trips_owner_start(owner_id, start_date)`。软删统一用 `deleted_at`（NULL=活跃）。

> 字段来源以 `AppState._loadCache` 实际 key 为准：`cache_transactions`、`cache_messages`（即家庭消息）、`cache_trips`。

### 4.3 打开与生命周期

```dart
// 懒加载单例（默认路径：getApplicationDocumentsDirectory()/lifeos_local.sqlite，NativeDatabase.createInBackground 不阻塞 UI）
final db = await LocalDatabase.open();            // 可注入 path: '...' 或 executor: QueryExecutor（测试 NativeDatabase.memory()）
await db.ensureSchema();                           // 幂等建表；open() 内已自动执行
await LocalDatabase.closeInstance();               // 或 db.close() / db.dispose()（幂等）
```

`open({String? path, QueryExecutor? executor})`：`executor` 非空时用注入的（测试用 `NativeDatabase.memory()`，每个实例独立 executor）；`path` 非空时 `NativeDatabase(File(path))`；否则懒加载 `getApplicationDocumentsDirectory()` 下默认文件。单例 `closeInstance()` 后下次 `open()` 重新创建。

### 4.4 首次启动迁移（`LocalDatabase.migrateFromLegacy`）

```dart
final result = await LocalDatabase.migrateFromLegacy(prefs);              // prefs = SharedPreferences 实例
// 或：await LocalDatabase.migrateFromLegacy(prefs, database: db, force: false);
```

流程（全在 `try/catch` 内，失败不删除任何旧缓存）：

1. **幂等判断**：`force=false` 且 `prefs.getBool('local_db_migrated_v1') == true` 且库内 `local_meta.legacy_migrated_v1 == '1'` 且行数与快照一致 → 直接返回 `MigrationResult.skipped(counts)`（`ok=true, skipped=true`）。校验插槽注入（测试 `_HookDb`/`_FailingVerifyDb`）可用于模拟校验失败。
2. **读旧缓存**：`cache_transactions`（兼容别名 `lifeos_transactions`）、`cache_messages`（兼容 `lifeos_family_messages`）、`cache_trips`（兼容 `lifeos_trips`）→ `jsonDecode`；空/缺失视为空列表；非 List / 元素非 Map / 损坏 JSON / 加密乱码 → 抛 `LocalDataException` → 回退。
3. **规范化**：按 `id` 去重（后者覆盖前者）、缺/空 `id` 跳过、金额容错（`num`、数字字符串、`"NaN"/"Infinity"/"-inf"` → 0）、布尔 `is_shared/is_pinned` 容错、字符串字段类型漂移容错、`raw_json` 保留原始对象；`occurred_at/created_at/updated_at` 缺失回退 `''`，`owner_id` 缺失回退 `''`，`type` 默认 `expense`，`confirm_status` 默认 `confirmed`，`kind` 默认 `payment`。
4. **批量写入**：在单个事务内 `customInsert` 批量写三张表（预编译 SQL + `variables`），并写 `local_meta` 标记。任一 SQL 异常 → 事务回滚，三表不留半截数据。
5. **校验**（`verifyMigration(snapshot)`）：重读三表（含软删行）比对——行数一致；逐 id 存在性；关键字段抽样一致（`owner_id`、`amount`（浮点容差）、`type`、`category`、`occurred_at`、`seq`、`content`、`title/city_name`、`start_date`、`deleted_at`、`raw_json` 等）。失败返回具体 `reason`（如 `transactions[t1].amount 不一致…`、`family_messages: 缺少行 id=m2`、`行数不足…`）。
6. **成功**：写 `local_db_migrated_v1=true`、`local_db_migration_version='1'`，清除 `local_db_degraded_v1` / `local_db_degraded_reason_v1`；**不删旧缓存**（回退安全网保留）。
7. **失败（任一步）**：回滚/不提交 → 写 `local_db_degraded_v1=true`、`local_db_degraded_reason_v1=<原因>`，返回 `MigrationResult(ok:false, fallback:'shared_preferences', reason:...)`；旧缓存原样保留，App 继续用 SharedPreferences；之后 `force` 重试成功后自动清除降级标记。

结果字段：`ok / skipped / fallback / reason / counts / migratedTransactions / migratedFamilyMessages / migratedTrips`，`degraded == !ok`，`toJson()` 可直接打日志。

### 4.5 后续增量接口

| 方法 | 行为 |
| --- | --- |
| `upsertTransactions(List<Map<String, dynamic>> rows)` / `upsertFamilyMessages` / `upsertTrips` | 按 `id` 幂等 upsert（`INSERT … ON CONFLICT(id) DO UPDATE SET …`，保留 `raw_json`；`id` 已存在则更新，不新增行） |
| `diffTransactions(rows)` / `diffFamilyMessages` / `diffTrips` → `LocalDiff` | 纯计算：`inserted / updated / unchanged / removed`（`removed` = 库内活跃但列表里消失的 id） |
| `syncTransactions(rows, {bool softDeleteMissing = false})` / `syncFamilyMessages` / `syncTrips` | diff 后单事务 upsert + 可选把消失的行软删（`deleted_at=now`，不物理删除；重新出现的行 upsert 时清空 `deleted_at` 复活） |
| `softDeleteTransactions(ids)` / `softDeleteFamilyMessages` / `softDeleteTrips` | 按 id 软删，返回受影响行数 |
| `counts()` → `LocalCounts` | 每表活跃行数 + 总行数（含软删） |
| `searchTransactions(keyword)` | 未软删行按 `note / category / counterparty` 关键字 LIKE 搜索（忽略大小写） |
| `readAll(table)` / `readMeta(key)` / `readLegacySnapshot(prefs)` | 调试/校验用只读接口；未知表名抛 `LocalDataException` |

接入建议（app_state 由 events-app 并发修改，本次未动）：在 `AppState.init()` 读到缓存后调用 `LocalDatabase.migrateFromLegacy(prefs)`；`result.ok == false` 时什么都不用改（仍走旧缓存路径），只在需要时读 `local_db_degraded_v1` 做诊断；服务端刷新拿到新列表后调用 `syncTransactions/syncFamilyMessages/syncTrips`（`softDeleteMissing: true`）保持离线表与缓存同一口径。示意代码见 patch-request §3。

## 5. 验证命令与结果

在 `D:\AI AL\lifeos\app` 下执行（均已实跑）：

| 命令 | 结果 |
| --- | --- |
| `flutter analyze --no-pub lib/services/widget_service.dart lib/services/local_db.dart test/widget_service_v18_test.dart test/local_db_v18_test.dart` | `Analyzing 4 items... No issues found! (ran in 1.4s)`（最终复跑） |
| `flutter test --no-pub test/widget_service_v18_test.dart` | `00:00 +19: All tests passed!` |
| `flutter test --no-pub test/local_db_v18_test.dart` | `00:00 +28: All tests passed!`（真实 SQLite 内存库） |
| `flutter test --no-pub test/widget_service_v18_test.dart test/local_db_v18_test.dart` | `00:00 +47: All tests passed!`（最终复跑，两文件 19+28 例全过） |
| `docs/v18/patch-requests/widget-drift.md` 的 diff 校验 | 在仓库外临时目录 `git apply -p1 --verbose`：Patch A、Patch B 依次 `Applied patch app/lib/main.dart cleanly.`；A+B 合并后的 `main.dart` 临时变体 `flutter analyze` 仅剩 baseline 已有的 `package:flutter/material.dart` deprecated info（0 error / 0 warning），变体与中间产物已删除，真实 `main.dart` 未改 |
| XML 合法性 + 资源交叉校验（PowerShell `[xml]` + 正则扫 `@color/@string/@drawable/@layout` 与 `R.id/R.string/R.color/R.drawable/R.layout`） | 13 个 XML 全部 OK；layout/info/manifest 引用的 21 个资源、Kotlin 中 17 个 `R.id.*` + 12 个 `R.string/R.color/R.drawable/R.layout` 全部存在，0 MISSING |

测试覆盖要点：
- **widget_service_v18_test（19）**：2 条安排上限（第 3 条丢弃）、按时间排序、超长标题截断到 14 runes 末尾 `…`、空白折叠、超长/宽字符时间；预算（剩余 1950/3000 → 35%、`¥1,950.00`/`¥3,000.00`/`35%`；超支 120/100 → ratio 1.0、percent 120、`¥-20.00`；无预算 → `budget_available=false`）；待核对 3 → `3 笔待核对`（排除他人 owner、纳入跨月未核对）、0 → `已清`；空状态 `has_data=false`；真实 `AppState()` 冒烟；`syncSnapshot` 写入全部 key + `updateWidget` 参数正确；`saveWidgetData` 第 3 次抛异常 → `ok=false, savedKeys=3` 且不调用 `updateWidget`；`updateWidget` 抛异常 → 失败结果；`buildSnapshot` 遇到非法 state → `build_failed`；真实 `HomeWidgetBridge` 无平台（MissingPluginException）时 `syncFromState`/`handleInitialLaunch`/`registerBackgroundRefresh` 全部优雅降级不崩；`buildSnapshotFromCache` 读 `cache_*`；`actionFromUri` 各变体。
- **local_db_v18_test（28）**：首次迁移成功（3 交易 / 2 消息 / 2 行程；字段、`raw_json`、软删行、标记写入、旧缓存原样保留）；再次调用幂等 `skipped`；prefs 标记为 true 但库被清空 → 自动重新迁移；`force` 重跑不产生重复行；`lifeos_*` 别名 key；重复 id 后者覆盖；空缓存；注入 executor 临时文件库；校验失败（金额被篡改 / 缺行 / 行数不足 / owner_id 不一致）→ 回滚 0 行 + `fallback:'shared_preferences'` + 降级标记 + 旧缓存不丢；损坏 JSON / 非 List / 非对象；非法金额 `abc/NaN/Infinity/-inf`；缺/空 id 跳过；失败后修复重试成功并清除降级标记；upsert 幂等与更新；diff/sync/`softDeleteMissing`/复活；`softDelete*` 与 `counts` 活跃/总行数；`searchTransactions` 忽略软删与大小写；`readAll` 未知表抛错；生命周期 close 幂等 / dispose / ensureSchema 幂等 / `readLegacySnapshot` 纯读不碰库 / 自定义 `QueryExecutor` 可替换。

> 未跑：`flutter build apk --debug --no-pub`（按分工由 lead 统一跑）；本机无 Kotlin 编译器实跑，Kotlin 仅做人工审阅 + 资源引用/XML 校验，见 §7。

## 6. 真机待验证项

1. **安装/升级后把小组件拖到桌面**：桌面选择器里应出现「LifeOS 今日」（4×2，预览为暖米白卡片）；`description`/`previewLayout` 在 Android 12+ 生效，旧版本使用 `initialLayout`。
2. **首次打开（从未同步）**：显示「打开 LifeOS 记录今天」+ 两个按钮；点「记一笔」冷启动进入「行动记账」tab；点「拍一拍」冷启动/热启动弹出「万能拍一拍即将开放」占位（合入 patch-request 后）。
3. **同步后刷新**：App 内记一笔 / 改预算 / 核对一笔后返回桌面，小组件 1–2 秒内更新：前 2 条安排（时间+截断标题）、预算文案+进度条、角标从 `N 笔待核对` 变 `已清`（绿色胶囊）；清空数据后回到空态。
4. **热启动深链**：App 在后台时点「记一笔」→ 直接切到行动记账 tab（`singleTop` + `onNewIntent` + `widgetClicked`）；冷启动走 `handleInitialLaunch`。
5. **后台回调（可选）**：合入 `registerBackgroundRefresh` 后，在最近任务里划掉 App，再用另一台设备/服务端改数据触发小组件更新，确认后台 isolate 能重建快照（个别厂商 ROM 可能限制后台 isolate，失败仅日志不影响前台）。
6. **超支 / 无预算 / 长标题 / 1 条安排** 四个边界在真机桌面（4×2 与拉宽到 5×2、调高）下的截断与排版；小米 HyperOS / 原生 Android 的圆角裁切是否符合预期。
7. **后台被杀 / 重启 / 调整尺寸**：系统重发 `APPWIDGET_UPDATE` 时按 `HomeWidgetPreferences` 最新快照重绘，角标与按钮保持可用。
8. **Drift 真机迁移**：首次 `LocalDatabase.open()` 触发 `getApplicationDocumentsDirectory()` + `sqlite3_flutter_libs` 加载；用真机旧缓存（`cache_transactions/cache_messages/cache_trips`）确认迁移后 `counts` 与旧列表条数一致、`local_db_migrated_v1=true`；模拟失败（如只读磁盘/损坏缓存）确认 `local_db_degraded_v1=true`、`fallback:'shared_preferences'` 且旧缓存仍在、App 仍可用。

## 7. 风险与说明

- **Kotlin 未经编译器验证**：`LifeOsWidgetProvider.kt` 按 Kotlin 2.x / AGP 9（项目 `build.gradle.kts`）常规写法；仅依赖 Android framework 与 `home_widget 0.11.0` 已确认存在的 `HomeWidgetLaunchIntent.getActivity(Context, Class<T>, Uri?)`。若 `flutter build apk` 报 Kotlin/资源问题，优先检查 `androidx.core` 是否被移除（已改用 `Color.parseColor` 常量避免该依赖）、`R` 引用（均在同包 `com.lifeos.lifeos_app`）、manifest merger（receiver 是否与插件/其它代理冲突）。
- **`?android:attr/progressBarStyleHorizontal` 在 RemoteViews 中的表现**：系统主题属性在 launcher 的 RemoteViews 上下文里通用；若极少数 ROM 进度条高度异常，可在布局改为 `style="@android:style/Widget.ProgressBar.Horizontal"`（不影响代码）。
- **`setInt(..., "setBackgroundResource", ...)` / `setInt(..., "setTextColor", ...)`**：均为 Android 文档中的 `@RemotableViewMethod` 反射调用，若个别 ROM 忽略，仅损失颜色切换，文字仍正确。
- **`updated_at_label` 由 Dart 侧生成**（`WidgetSnapshot.updatedAtLabel`），原生仅展示；为空时显示「尚未同步」。
- **未改 `pubspec.*` / `pubspec.lock` / `.env` / `server/` / `release/`**；未 `git commit`。
