# v2.0 全局一搜直达（服务端 + App 端）交付说明

> 代理：`search-app`　范围：`GET /api/search` HTTP 端点、App 搜索服务 / 页面 / 测试 / 文档。
> 未修改任何禁改文件（`server/src/app.ts`、`server/src/db/*`、`app/lib/main.dart`、`app/lib/widgets/app_drawer.dart`、`app/lib/services/app_state.dart`、`app/lib/services/api_client.dart`、`app/pubspec.yaml`、`app/lib/theme/tokens.dart`、`docs/v18/CONTRACT.md`、其他代理负责的页面）。

## 1. 改动文件

| 文件 | 状态 | 说明 |
| --- | --- | --- |
| `server/src/routes/search.ts` | 新增 | `registerSearchRoutes(app)` + `GET /api/search`；解析/映射逻辑导出便于单测与脚本复用 |
| `server/scripts/check-v18-search.mts` | 新增 | 临时 SQLite + `buildApp().inject` 真实 HTTP 验收（未注册时按 `check-v20-assets-memories.mts` 模式自注册兜底） |
| `docs/v18/patch-requests/search-app.md` | 新增 | 给 lead 的 `server/src/app.ts` 注册 patch（已合入） |
| `app/lib/services/search_service.dart` | 新增 | `SearchService`、`SearchService.fromState(state)`、`SearchItem` / `SearchResult` / `SearchAvailableType`、`kSearchTypeLabels` |
| `app/lib/pages/global_search_page.dart` | 新增 | `GlobalSearchPage`：搜索框、防抖、类型 chips、结果/加载/空/错误/引导态、按 `target` 深链跳转 |
| `app/test/global_search_v18_test.dart` | 新增 | `MockClient` + fake `AppState` 的 7 个 widget 测试 |
| `docs/v18/search-app.md` | 新增 | 本文档 |

## 2. API 响应契约

### 2.1 请求

```
GET /api/search?q=<关键词>&types=<可选，逗号分隔实体类型>&limit=<可选，1..20>
X-API-Key: <成员 API Key>
```

| 参数 | 规则 |
| --- | --- |
| `q` | 必填；`trim` 后为空或缺失 → `400 { "error": "invalid_query", "message": "搜索关键词不能为空" }`（沿用 app.ts 扁平错误包络，`HttpError(400, 'invalid_query', ...)`） |
| `types` | 逗号分隔实体类型；只保留 `FTS_ENTITY_TYPES` 白名单内项（去重、保序）；白名单外忽略；全部非法/为空 → 不过滤（搜全部类型） |
| `limit` | 默认 10；解析为整数后夹在 `1..20`；非数字回退默认 10 |

鉴权：与现有路由一致（`req.member.id`，`buildApp()` 下由 `X-API-Key` 注入）。可见性完全复用 `searchFts` 内建过滤：`visibility='family' OR owner_id=<当前成员>`；`sensitive_docs` 不在 FTS 索引中，永不出现。

### 2.2 成功响应 `200`

```json
{
  "query": "周末",
  "total": 2,
  "items": [
    {
      "entityType": "transactions",
      "entityTypeLabel": "账单",
      "entityId": "tx-1",
      "title": "周末超市采购",
      "snippet": "餐饮 · ¥128.50",
      "date": "2026-12-20",
      "target": "transactions"
    },
    {
      "entityType": "todos",
      "entityTypeLabel": "待办",
      "entityId": "todo-1",
      "title": "周末整理清单",
      "snippet": "把周末出行要带的东西列成清单",
      "date": "2026-12-18",
      "target": "todos"
    }
  ],
  "availableTypes": [
    { "type": "transactions", "label": "账单" },
    { "type": "todos", "label": "待办" },
    { "type": "homework", "label": "作业" },
    { "type": "trips", "label": "行程" },
    { "type": "assets", "label": "资产" },
    { "type": "pantry_items", "label": "冰箱库存" },
    { "type": "recipes", "label": "菜谱" },
    { "type": "shopping_items", "label": "购物清单" },
    { "type": "family_messages", "label": "家庭消息" },
    { "type": "price_alerts", "label": "价格提醒" },
    { "type": "price_records", "label": "价格记录" },
    { "type": "asset_documents", "label": "资产票据" }
  ]
}
```

- `items` 由 `FtsSearchHit` 映射（服务端 `toSearchResultItem`）：只输出上述 7 个字段，**不输出** `ownerId` 等隐私列。
- `title` 为空回退 `''`；`snippet` 取 FTS `snippet(...)` 摘录并规整空白；`date` 为空回退 `''`。
- `total === items.length`（当前为一页上限内的命中数）。
- `availableTypes` 来自 `FTS_ENTITY_TYPES` × `FTS_ENTITY_LABELS`（12 类，顺序固定），供 App 渲染筛选 chips；与本次 `types` 过滤无关，始终返回全量。
- 错误：`400 { error: 'invalid_query', message }`；未鉴权/无效 Key 沿用全局 `401` 包络。

### 2.3 `target` 映射（服务端 `SEARCH_TARGETS`）

| entityType | label | target |
| --- | --- | --- |
| `transactions` | 账单 | `transactions` |
| `todos` | 待办 | `todos` |
| `homework` | 作业 | `homework` |
| `trips` | 行程 | `trips` |
| `assets` | 资产 | `assets` |
| `pantry_items` | 冰箱库存 | `pantry` |
| `recipes` | 菜谱 | `recipes` |
| `shopping_items` | 购物清单 | `shopping` |
| `family_messages` | 家庭消息 | `family_chat` |
| `price_alerts` | 价格提醒 | `price_alerts` |
| `price_records` | 价格记录 | `price_records` |
| `asset_documents` | 资产票据 | `asset_documents` |
| 其他（未来新增未登记类型） | 服务端 label | `unknown` |

## 3. App 端实现

### 3.1 `app/lib/services/search_service.dart`

- `SearchService({required baseUrl, required apiKey, http.Client? httpClient, Duration timeout = 15s})`
  - 发 `GET <cleanBaseUrl>/api/search?q=...&types=...&limit=...`，头部 `Accept: application/json`，`apiKey` 非空时带 `X-API-Key`；`types` 为 null/空时不带该参数；`limit` 为 null 时不带（由服务端默认 10）。
  - `SearchService.fromState(state)`：读取 `state.client` 的 `baseUrl` / `apiKey`（不改 `api_client.dart` / `app_state.dart`）。
  - 非 200 用 `apiExceptionFromResponse` 抛 `ApiException`（message 直接展示）；超时 / 连接失败转中文提示。
- `search({required String query, List<String>? types, int? limit}) → Future<SearchResult>`；`query.trim()` 为空直接返回 `SearchResult.empty` 不发请求。
- 模型：`SearchResult{query,total,items,availableTypes}`、`SearchItem{entityType,entityTypeLabel,entityId,title,snippet,date,target}`、`SearchAvailableType{type,label}`；`kSearchFallbackTypes` / `kSearchTypeLabels` 仅作 `availableTypes` 缺失兜底。

### 3.2 `app/lib/pages/global_search_page.dart`

构造签名（**给 lead 接线用**）：

```dart
class GlobalSearchPage extends StatefulWidget {
  const GlobalSearchPage({
    super.key,
    required this.state,        // AppState
    this.initialQuery,          // 可选：带入初始关键词，非空时进页即搜一次
    this.service,               // 可选：仅测试/复用注入；默认 SearchService.fromState(state)
  });
}
```

import 路径：`import 'pages/global_search_page.dart';`（`main.dart` 位于 `app/lib/`，相对路径）或 `package:lifeos_app/pages/global_search_page.dart`。

行为：

- 顶部 `TextField`（`autofocus: true`，`ValueKey('global-search-input')`，`textInputAction: search`，清除按钮 `ValueKey('global-search-clear')` 仅在有输入时出现）。
- 输入防抖 `kGlobalSearchDebounce = 300ms`：连续输入只在停顿 300ms 后发一次请求；键盘提交立即搜并取消待触发防抖；清空输入/空白输入回到引导态且不再发请求；过期响应通过请求序号丢弃。
- 类型 chips：`全部`（`ValueKey('global-search-chip-all')`）+ 响应 `availableTypes`（服务端未返回时用本地 12 类兜底），横向滚动不溢出；选中某类立即以 `types=<type>` 重搜，切回全部不带 `types`。
- 状态：引导态（`global-search-guide`：图标 +「一搜直达」+ 可搜索范围说明）、加载态（转圈 `global-search-loading`）、错误态（`global-search-error`：「搜索失败」+ 服务端 message + 重试按钮 `global-search-retry`）、空结果态（`global-search-empty`：「没有找到相关记录」+「仅搜索你有权查看的家庭共享与个人记录…」）、结果列表（`global-search-results` + 顶部「找到 N 条记录」`global-search-summary`）。
- 结果卡片用 `AppCard` + DS2.0 tokens（`kGapPage` / `kGapItem` / `kPadCard`）：类型徽标（`Flexible` + 省略）、日期、标题（最多 2 行省略）、snippet（最多 3 行省略）；窄屏不溢出。
- 点击结果 `_openItem(item)` 按 `target`：

| target | App 行为 |
| --- | --- |
| `trips` | `Navigator.push` → `TravelPage(state: state)` |
| `assets` / `asset_documents` | → `AssetsDepreciationPage(state: state)`（大件资产页；目前无独立资产票据页，若后续新增 `AssetMaintenancePage` 可在 `_openItem` 单点替换） |
| `recipes` | → `KitchenPage(state: state)` |
| `pantry` | → `PantryInsightsPage(state: state)` |
| `shopping` | → `FamilyHubPage(state: state)`（家庭协作中心默认 tab 0「购物」；`WishlistPage` 是个人心愿单/价格追踪，不用于共享购物清单） |
| `homework` | → `HomeworkPage(state: state)` |
| `family_chat` | → `FamilyChatPage(state: state)` |
| `todos` | → `ActionPage(state: state)`（默认 tab 0「待办」） |
| `price_alerts` / `price_records` | → `const WishlistPage()`（价格追踪首页：心愿条目 + 目标价提醒） |
| `transactions` | 现有 `ActionPage` 无对外 tab 参数、无法直达 tab 1「私人记账」→ SnackBar：`账单 · <标题>（请前往「行动」页切换到「私人记账」查看）` |
| 其他 / `unknown` | SnackBar：`<类型标签> · <标题>（请从对应模块查看）` |

> 所有分支都不会抛异常；`Navigator.push` 使用 `MaterialPageRoute<void>`。后续若 `ActionPage` 增加 `initialTab`，只需改 `_openItem` 的 `'transactions'` 分支为 `ActionPage(state: state, initialTab: 1)`。

## 4. 给 lead 的接线说明（`app/lib/main.dart`）

> `main.dart` 当前由 events-app 在改，本代理未触碰。以下是基于当前读到结构的建议（行号可能随并行改动漂移，请按锚点插入）。

1. 在 `main.dart` 页面 import 区（当前第 5–8 行 `pages/action_page.dart` 等附近）新增：

```dart
import 'pages/global_search_page.dart';
```

2. 在 `_LifeOsAppState` 中（`_openDrawer` / `_toggleTheme` 一带）新增：

```dart
/// 侧栏「全局搜索」：关闭抽屉后推入 v2.0 全局一搜直达页。
void _openGlobalSearchFromDrawer() {
  _scaffoldKey.currentState?.closeDrawer();
  if (!mounted) return;
  Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => GlobalSearchPage(state: _state)),
  );
}
```

3. 在当前约第 186 行的 `AppDrawer(` 调用里追加回调：

```dart
drawer: AppDrawer(
  state: _state,
  onOpenSettings: _openSettingsFromDrawer,
  onToggleTheme: _toggleTheme,
  onGlobalSearch: _openGlobalSearchFromDrawer, // ← 新增
),
```

`AppDrawer` 已有 `this.onGlobalSearch`（`app_drawer.dart:653-657` 的「全局搜索」QuickAction，未接线时显示「即将开放」），接线后即打开本页；`AppDrawer` 测试/其他入口无需改动。如需从别处带入关键词，可传 `GlobalSearchPage(state: _state, initialQuery: '...')`。

## 5. 验证命令与结果

### 5.1 服务端（`D:\AI AL\lifeos\server`）

```powershell
npx tsc --noEmit
# 退出码 0（无输出）

npx tsx scripts/check-v18-search.mts
# NOTE  app.ts 已注册 /api/search，走真实接线
# ... 73 通过 / 0 失败
```

脚本覆盖：家庭可见记录（交易/待办/作业/行程/资产/库存/菜谱/购物/家庭消息/价格提醒/价格记录/资产票据）可搜；成员 B 搜不到成员 A 的私有交易/待办/self 行程/self 资产文档；可见性 family→self 后立即搜不到；`sensitive_docs` 永不出现；空 `q` → 400 `invalid_query`（及缺 `q`、纯空白）；`types` 单类型/多类型/非法忽略/全非法不过滤；`limit` 默认 10、`0→1`、`99→20`、非法回退 10；结果带 `entityType/entityTypeLabel/entityId/title/snippet/date/target`；`availableTypes` 12 类；`target` 映射；不泄露 `ownerId`；未带 Key 401。lead 合入 `app.ts` 后已重跑确认走真实接线（首行打印 `app.ts 已注册 /api/search`），全部通过。

### 5.2 App 端（`D:\AI AL\lifeos\app`）

```powershell
flutter test --no-pub test/global_search_v18_test.dart
# 00:02 +7: All tests passed!

flutter analyze --no-pub lib/services/search_service.dart lib/pages/global_search_page.dart test/global_search_v18_test.dart
# No issues found! (ran in 2.6s)
```

widget 测试（`MockClient` 记录请求、fake `AppState`、不联网）：

1. 搜索框 `autofocus: true`、空输入显示引导态与「全部」chip、无请求；
2. 300ms 防抖：连续输入期间 0 请求，到期后仅 1 次 `GET /api/search?q=周末`（`/api/search` 路径、`X-API-Key` 携带、无 `types`），渲染类型徽标/标题/snippet/日期/总数；
3. 点「待办」chip → 第二次请求带 `types=todos`，仅展示待办；点「全部」→ 第三次请求无 `types`；
4. 空结果态：「没有找到相关记录」+ 权限提示；
5. 错误态：展示服务端 message「服务暂时不可用」+ 重试按钮，重试后恢复结果；
6. 清除按钮：清空回到引导态，500ms 内不再发请求；
7. 点击结果：`pantry` 结果 `Navigator.push` 到 `PantryInsightsPage` 不崩溃并可返回；`transactions` 结果弹出 SnackBar「账单 · 物业费缴纳…」，不崩溃。

## 6. 备注 / 已知边界

- 私人账单（`transactions`）暂无 `Navigator.push` 直达 tab 1 的能力，按任务约定降级为 SnackBar 提示记录类型与标题；共享家庭账单同样走该提示（`ActionPage`/`AssetsPage` 均未暴露 `initialTab`）。
- `asset_documents` 目前无独立票据页（v20 文档提到 `listAssetDocuments` 服务已就绪但页面未落地），暂跳 `AssetsDepreciationPage`；页面落地后改 `_openItem` 一处即可。
- `WishlistPage` 使用既有 `PriceService.instance`（非 `state.client`），沿用现有价格追踪页的取数方式。
- `search-app` 未执行任何 git commit / reset / checkout。
