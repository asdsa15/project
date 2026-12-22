# LifeOS v1.6 · 油价多源/兜底、天气服务端缓存、心愿价格追踪

> 范围：方案 A.8.4（油价多源 + 静态兜底 + 调价窗口估算）、A.8.5（单机可落地的天气服务端缓存）、0.6/G（心愿单条目价格追踪：条码、来源、目标价、价史、目标价提醒）。
> 所有数据只在本机 SQLite；不引入新依赖、不引入任何 API Key；油价/天气源均为公开且无需 Key 的页面。

## 1. 数据模型与迁移

### 1.1 `wishlist_items` 新增列

| 列 | 类型 | 说明 |
| --- | --- | --- |
| `barcode` | TEXT | 条码（EAN/UPC/店内码等），规范化后 4–32 位字母数字（`normalizeBarcode`） |
| `price_source` | TEXT | 最近一次价格来源：`manual` / `screenshot` / `scan` / `import` |
| `target_price` | REAL | 目标价（>0，最多两位小数）；为 NULL 表示未设 |
| `price_history_json` | TEXT | **规范化**后的价史 JSON 数组：`[{ "at": ISO8601, "price": number, "source": enum, "note"?: string }]` |

- `server/src/db/schema.sql` 已包含上述列；`server/src/db/index.ts` 的 `migrateExtraColumns` 会为旧库**幂等**补列。
- 写入侧：`server/src/lib/resources.ts` 的 wishlist 可写字段清单已包含 `barcode`、`price_source`、`target_price`、`price_history_json`，因此旧接口 `POST/PATCH /api/wishlist` 可直接写这些字段；其中 `price_history_json` 经 `normalize` 钩子规范化。
- 读取兼容（`server/src/lib/price-tracker.ts`）：
  - `parsePriceHistory(raw)` 接受：规范数组、JSON 字符串、旧版 `[{date, price}]`、`[{at, price}]`、`[{time, price}]`、`[{ts, price}]`、裸数字数组 `[9.9, 10.5]`、带 `value`/`amount`/`p` 等别名对象。
  - 规则：非正数/非数值丢弃；缺来源的旧条目一律记 `source:'import'`；缺时间的记 epoch（1970-01-01T00:00:00Z，排序最前）；输出按时间升序（同一时间保留原顺序），价格四舍五入到两位小数（`Math.round(n*100)/100`），非有限值丢弃。
  - `migratePriceHistoryJson(raw)` 输出规范 JSON 字符串或 `null`；**幂等**（对已规范数据再迁移结果不变）。`migrateWishlistHistories(db, ownerId?)` 批量为本人/全部条目落库规范化结果。

### 1.2 `price_alerts` 表（目标价提醒）

`ensurePriceSchema(db)` 在每次价格路由注册/请求时 `CREATE TABLE IF NOT EXISTS`，旧库无需手工迁移：

```sql
CREATE TABLE IF NOT EXISTS price_alerts (
  id TEXT PRIMARY KEY, owner_id TEXT NOT NULL REFERENCES members(id), item_id TEXT NOT NULL,
  title TEXT NOT NULL, message TEXT NOT NULL, price REAL NOT NULL, target_price REAL NOT NULL,
  dedup_key TEXT NOT NULL UNIQUE, created_at TEXT NOT NULL, read_at TEXT
);
CREATE INDEX IF NOT EXISTS ix_price_alerts_owner ON price_alerts(owner_id, created_at);
```

## 2. 价格追踪后端

### 2.1 `server/src/lib/price-tracker.ts`（纯函数 + 数据访问）

- 枚举：`PRICE_SOURCES = ['manual','screenshot','scan','import']`，`normalizePriceSource` 非法值回落 `manual`。
- 校验：`parsePositivePrice` 只接受有限正数（字符串可带 ¥/￥/元/逗号/空白，拒绝 0、负数、NaN、Infinity、科学计数异常值），并按两位小数四舍五入；`parseOptionalTargetPrice`：`null`/空串 → `null`（清空），非正数 → `undefined`（非法）。
- 统计：`computePriceStats(rawHistory, targetPrice)` → `{ current, current_at, lowest, lowest_at, count, target_price, at_target, gap_to_target, latest_source, history }`；**当前价 = 时间最新一条**，**历史最低 = 全量独立计算**（不随当前价变化）；`gap_to_target = max(0, target_price - current)`，`at_target = current != null && target_price != null && current <= target_price`。
- 记录：`recordPrice(db, ownerId, input)`：`item_id` 或 `barcode` 二选一（barcode 只匹配**当前成员本人**的条目）；校验正数、来源枚举、时间格式；追加价史 → 更新 `price_history_json`、`price_source`、`updated_at`、`change_seq`；若 `price <= target_price` 则写一条提醒（见 2.2）。返回 `{ item, record, at_target, alert_created, alert, history }`。
- 删除：`deletePriceRecord(db, ownerId, itemId, matcher)`：`index` / `at` / `price` 至少其一；删除后重算当前价（置空最新价字段）与最低价；条目/记录不存在返回 404。
- 条码查询：`getLocalHistoryByBarcode(db, ownerId, barcode)`：规范化条码 → 仅本人、未删除条目；返回 `{ barcode, items: PriceItemSummary[], history, current, lowest, lowest_at, count }`。
- 提醒：`listPriceAlerts`（可按 `unread` / `limit`）、`countUnreadPriceAlerts`、`markPriceAlertRead`、`markAllPriceAlertsRead`、`unreadAlertCountByItem`。
- 截图识价辅助：`normalizeRecognizedPrice(raw)` → `{ title?, price?, currency?, shop?, barcode?, note? }`（只保留可信字段，价格同样正数两位小数、条码规范化）；`buildPriceRecognizeMessages(dataUrl)` 构造 vision 消息。

### 2.2 目标价提醒的幂等（不重复轰炸）

- 去重键：`targetAlertDedupKey(itemId, targetPrice) = "wishlist-target:{itemId}:{targetPrice.toFixed(2)}"`；`price_alerts.dedup_key` 有 `UNIQUE` 约束，写入用 `INSERT ... ON CONFLICT(dedup_key) DO NOTHING` 语义。
- 语义：同一心愿条目、同一目标价**只提醒一次**（无论后续记录多少次 ≤ 目标价的价格）；用户把目标价改成新值后，新目标价对应新的 dedup 键，可再次提醒；`POST /alerts/:id/read` 或 `/alerts/read-all` 只置 `read_at`，不删除行，因此已读后旧目标价不会再次轰炸。
- 提醒记录在 `price_alerts`（本人维度），没有另写 inbox；前端在心愿价格页顶部「到达目标价」提醒条 + 未读角标展示。

### 2.3 `server/src/routes/prices.ts`（`registerPriceRoutes(app)`，`app.ts` 注册）

所有接口要求登录成员 `req.member.id`，并且只操作本人条目。

| 方法/路径 | 作用 | 主要入参 / 出参 |
| --- | --- | --- |
| `GET /api/prices/items` | 心愿价格追踪列表 | `{ items: PriceItemSummary[], unread_alerts, unread_by_item }`；每项含 `id,title,url,platform,barcode,status,current_price,target_price,price_source,last_checked_at,updated_at, stats:{ current,current_at,lowest,lowest_at,count,target_price,at_target,gap_to_target,latest_source,history }` |
| `GET /api/prices/items/:id` | 条目详情 | `{ item }`，404 `item_not_found` |
| `PATCH /api/prices/items/:id` | 改标题/条码/目标价/来源 | `title?, barcode?(null 清空), target_price?(null 清空), clear_target?, price_source?`；strict schema，返回 `{ item, idempotent:true }`；失败固定 `patch_failed`（不泄露底层 SQL 错误） |
| `POST /api/prices/record` | 记录价格（201） | `{ item_id? , barcode?, price, source?, note?, at? }`（`item_id`/`barcode` 至少其一）；返回 `{ ok:true, item, record, at_target, alert_created, alert, history }`（`alert` 为本次新产生的提醒或 null；`alert_created:false` 表示去重未新建或未到目标价） |
| `GET /api/prices/items/:id/history` | 条目价史 | `{ item_id, ...stats }`（stats 含 `history` 完整价史） |
| `DELETE /api/prices/items/:id/history` | 删除价史记录 | `?index=` 或 `?at=` 或 `?price=`；返回 `{ ok:true, item, removed: PricePoint[], history }` |
| `GET /api/prices/barcode/:barcode` | 按条码查本人本地历史 | `{ ok:true, barcode, items, history, current, lowest, lowest_at, count }` |
| `GET /api/prices/alerts` | 提醒列表 | `?unread=1&limit=` → `{ alerts, unread }` |
| `POST /api/prices/alerts/read-all` | 全部已读 | `{ ok:true, updated }` |
| `POST /api/prices/alerts/:id/read` | 单条已读 | `{ ok:true, alert }`，404 `alert_not_found` |
| `POST /api/prices/migrate-history` | 本人旧价史批量规范化落库 | `{ ok:true, checked, updated }` |
| `POST /api/prices/recognize` | 截图识价（独立 helper，不改 `recognize.ts`） | `{ image_base64, mime? }`；未配置大模型 → 503 `llm_not_configured`；调用失败 → 502 `recognize_failed`；成功 → `{ ok:true, fields:{title?,price?,barcode?,...}, warnings, local_matches?, model, usage }` |

截图识价走现有模型层导出：`isLlmConfigured` / `extractJsonObject` / `LlmResult` / `meteredCompletion`（`server/src/lib/llm.ts` + `quota.ts`，按成员计费与限流），不修改 `llm*.ts` 与 `recognize.ts`。

错误体沿用项目风格：`{ error: { code, message } }`（`HttpError`），校验失败统一 400 `invalid_body` / 业务码（`invalid_price` / `invalid_source` / `item_not_found` / `no_item` 等）。

## 3. 油价多源 + 兜底

### 3.1 `server/src/lib/oil-price.ts`

- 实时源顺序（`OIL_LIVE_SOURCES`）：`qiyoujiage`（奇游油价网，`http://www.qiyoujiage.com/{slug}.shtml`，原有源）→ `youjiacha`（油价查，`https://www.youjiacha.com/youjia/{slug}/`）→ `xiaoxiongyouhao`（小熊油耗，`https://www.xiaoxiongyouhao.com/fprice/proilprice.php?province=...`）。均为公开页面、无需 Key；单源超时 `OIL_SOURCE_TIMEOUT_MS = 8000ms`；每个源尝试结果（`{name,label,url,ok,ms,reason?}`）记录在 `attempts`。
- 字符集处理：`decodeOilHtml(bytes, contentType)` 支持 GBK/GB2312 页面（按声明或启发式解码）。
- 解析：`parse*`（奇游/油价查/小熊油耗各自解析 92/95/98/0 号挂牌价、更新时间、页面「下次调价」提示 `next_adjust_hint` / `next_adjust_cue`）；某源缺 98 时不编造（如小熊油耗只返回 92/95/0）。
- 首次成功即返回，不再触达后续源；全部失败 → `buildStaticOilFallback`：
  - `source='static'`、`source_name='static'`、`source_kind='static'`、`source_label='内置兜底参考价（非实时）'`、`stale=true`、`fallback=true`、`updated_at='2026-12-11T00:00:00+08:00'`（`OIL_STATIC_AS_OF`，数据截至日）；按省份取 `STATIC_PROVINCE_PRICES`，未知省份用北京参考价并在 `rawText` 明示；`next_adjust_hint=null`。
- 实时源成功结果：`source_name` / `source_label` / `source_kind:'live'` / `updated_at`（来源处时间）/ `fetched_at` / `stale:false` / `fallback:false` / `attempts`。
- `fetchOilPriceWithFallback(region, deps)`：可注入 fetch / now / sources / timeoutMs；`briefing-sources.ts` 的 `fetchOilPrice(provinceOrCity, city, deps)` 委托给它（保留旧签名与原始 `source` URL / `rawText` / `isNational` 字段）。
- 调价窗口估算（**明确是估算提示，非官方公告**）：
  - `estimateNextOilAdjust(now, opts)`，选项：`intervalWorkdays`（默认 10）、`holidays`（跳过配置的法定节假日；未配置只跳周末）、`knownWindows`（已知生效日优先，`estimate:false`）、`anchorDate`（上一次调价生效日，默认 `OIL_STATIC_AS_OF = 2026-12-11`）、`hintEffectiveDate`（来源页面提示优先采用，但仍标 estimate）。
  - 返回 `{ rule, estimate, next_adjust_date, window_date, days_left, note, disclaimer, ... }`：`next_adjust_date` 为生效日（当日 0 时），`window_date` 为生效日前一天（24 时开窗）；`note` 示例：`按「10 个工作日一调」估算，2026-12-25 0 时（2026-12-24 24 时）窗口开启；估算提示，以国家发改委公告为准`。
  - `addWorkdays(from, interval, holidays)` 纯函数估算；`shanghaiToday(now)` 取东八区日历日。
- 前端/简报兼容：`parseOilPrice` 对无 v1.6 元信息的旧 mock 仍正常，字段确定不为 `undefined`；`oilSourceMeta(oil)` 输出来源标注元信息。

### 3.2 简报响应与卡片

- 简报行 `oil_price_json` 在原有 `{summary, is_rising, region, price_type, effective_at, source, unit, ...}` 上新增：`source_name, source_label, source_kind, updated_at, fetched_at, stale, fallback, attempts, next_adjust_date, window_date, adjust_estimate, adjust_note`（缺省由 `parseOilPrice` 补齐 `source_label`/`source_kind`/`stale`）。
- `app/lib/widgets/oil_price_card.dart`：
  - 来源徽标：实时源显示来源中文名（奇游油价网 / 油价查 / 小熊油耗）；静态兜底显示「内置兜底参考价（非实时）」，并加警示色标签 **非实时** + 数据截至时间 `updated_at`；
  - 数据时间行：`更新于 updated_at`（实时为来源时间；静态为截至日）；
  - 调价提示行：显示 `next_adjust_date` 与 `window_date`，带「估算」前缀（非官方）；
  - `isOilStaticFallback(oil)`：仅依据 `oil_source_kind=='static'` / `oil_source=='static'` / `oil_fallback==true` / `source=='static'` 判定；**不**把实时源的 `oil_stale` 当作静态兜底（实时源成功即 live）。

## 4. 天气服务端缓存

### 4.1 `server/src/lib/weather-cache.ts`

- `class WeatherCache`：按城市 key（`buildWeatherCacheKey({province, city, district}) = 'province/city/district'`，去空白、拉丁字母小写、空段省略）缓存 `RawWeather`。
- 默认策略（可用环境变量覆盖）：
  - `WEATHER_CACHE_TTL_MS`：新鲜期，默认 10 分钟（`DEFAULT_WEATHER_TTL_MS`）；
  - `WEATHER_CACHE_STALE_MS`：旧缓存最大可陈旧时长，默认 6 小时（`DEFAULT_WEATHER_MAX_STALE_MS`），超过后不再把旧数据当有效天气返回（`ok:false`）；
  - `DEFAULT_WEATHER_CACHE_MAX_ENTRIES = 256`（LRU 淘汰）；`WEATHER_CACHE_MAX_ENTRIES` 可覆盖。
- 行为：
  - TTL 内直接命中（`cached:true, stale:false`）；`refresh` 可强制刷新；
  - TTL 过期后尝试上游刷新；**刷新失败不覆盖旧缓存**，返回旧值并标 `stale:true`，附旧数据 `fetched_at` / `expires_at`；
  - 同 key 并发请求合并为一次上游调用（single-flight）；
  - 上游返回空壳（无温度且无描述）不写缓存；
  - 上游调用走 `briefing-sources.ts` 的 `fetchWeather`（Open-Meteo 优先 → wttr.in 兜底，自带 5s 超时），**不涉及任何 API Key**。
- `createDefaultWeatherFetcher(fetchWeatherImpl)` 适配 `fetchWeather` 签名；`WeatherCache` 构造可注入 `fetcher` / `now` / `ttlMs` / `maxStaleMs` / `maxEntries`（测试用）。
- `server/src/routes/geo.ts`：模块级单例 `WeatherCache`（`setWeatherCacheForTest` 供测试替换）；路由 `GET /api/weather?city=&province=&district=&refresh=`。

### 4.2 `GET /api/weather` 响应

```jsonc
{
  "ok": true, "city": "成都", "key": "四川/成都",
  "weather": { "city": "成都", "tempC": 12, "feelsLikeC": 10, "desc": "多云", "humidity": 60, "windKmph": 8, "rainChance": 10, "source": "open-meteo", "degraded": false, "valid_at": "..." },
  // 兼容旧客户端直连解析的扁平字段（与 RawWeather 同名同形）
  "tempC": 12, "feelsLikeC": 10, "desc": "多云", "humidity": 60, "windKmph": 8, "rainChance": 10, "source": "open-meteo", "degraded": false, "fetched_at": "...", "valid_at": "...",
  "cached": true, "stale": false, "expires_at": "...", "checked_at": "..."
}
```

- 缺少 `city` 时返回 `ok:false, error:'缺少 city 参数'`（HTTP 200，兼容旧客户端）；参数类型非法 400 `invalid_weather_query`；上游全失败且无可用旧缓存 → `ok:false, weather:null, error:...`；有过期但仍在陈旧上限内的旧缓存 → `ok:true, stale:true, weather:旧值`。
- 响应中不包含任何 API Key（上游无需 Key）。

### 4.3 客户端 `app/lib/services/weather_service.dart`

- 新增服务端缓存优先路径：`GET {server}/api/weather?city=&province=&district=`（带 `Authorization: Bearer <api_key>` 仅在配置了服务端时）；
- `WeatherNow.fromServerCache` / `_parseServerWeather`：解析 `{ok, weather|扁平字段, stale, fetched_at, source, ...}`；`fromServerCache:true` 且 `stale:true` 时界面标注旧数据时间；
- 失败或服务端未配置（`debugConfigLoader` / SharedPreferences 无 `server_url`）时**降级旧的 Open-Meteo/wttr.in 直连逻辑**，用户无感；
- 测试环境（`FLUTTER_TEST=true` 且未注入 `debugConfigLoader`）不读真实 SharedPreferences，直接走旧直连路径（由注入的 `HttpOverrides` 接管），避免测试挂起；
- 不新增、不读取、不打印任何第三方 Key。

## 5. Flutter：心愿价格追踪

### 5.1 `app/lib/services/price_service.dart`

- 配置来源：`server_url` / `api_key`（SharedPreferences 或 `debugConfigLoader`，与其它 service 同源）；未配置抛 `PriceApiException('尚未连接服务器')`-类错误（UI 显示「尚未连接服务器」）。
- 纯函数/模型：`PricePoint`（`at/price/source/note`，`fromJson/toJson`）、`PriceStats`（`history, current, currentAt, lowest, lowestAt, targetPrice, gapToTarget, latestSource`，`atTarget` 为 getter）、`priceSourceLabel`、`normalizePriceSourceValue`、`formatPrice`、`parsePriceHistoryJson`（旧格式兼容）、`computePriceStats`（与服务端同口径：当前=最新、最低=全量、目标缺口）等；单测直接覆盖。
- 方法：`listItems()`、`createWishItem({title, platform?, barcode?, targetPrice?})`（POST `/api/wishlist`）、`recordPrice({itemId?, barcode?, price, source?, note?, at?})`、`itemDetail(id)`、`updateItem(id, {title?, barcode?, targetPrice?, clearTarget?, priceSource?})`、`deleteRecord(itemId, {index?, at?, price?})`、`historyByBarcode(barcode)`、`listAlerts({unreadOnly})`、`markAlertRead(id)`、`markAllAlertsRead()`、`migrateHistory()`、`recognizePrice({imageBase64, mime})`。
- 错误：`PriceApiException(statusCode, message)`；401/403 给出可读文案，不泄露服务端堆栈。

### 5.2 `app/lib/pages/wishlist_page.dart`（`WishlistPage`）

- 顶部：提醒条（未读到目标价的提醒，可单条已读/全部已读，未读角标）；离线/未连接服务器空态提示「尚未连接服务器」+ 说明。
- 心愿列表：每条显示 标题、当前价、**历史最低**、目标价（未设显示「未设目标价」）、来源标签（手动/截图/扫码/导入）、条码（如有）、到达目标价标记、未读提醒数；
- 操作：`添加价格`（底部弹窗：价格、来源、备注、时间；可只填价格）、`编辑`（标题/目标价/条码）、`历史`（价史列表，可删除单条；无新包图表——用条形/圆点列表按价格相对高度绘制）、`扫码/条码`入口：
  - 若工程已声明 `mobile_scanner` 依赖则提供相机扫码；**当前 pubspec 未引入该依赖**，因此不引入新包，提供**条码输入**对话框 + 调用 `historyByBarcode` 展示本地历史 + 直接按条码记录价格；
- `新建心愿`：标题、可选目标价、条码、平台；成功后刷新。
- 页面入口：`app/lib/pages/action_page.dart` 的待办工具条原有「心愿单」`ActionChip` 之后新增 `ActionChip(key: Key('wishlist_price_tracking_entry'), label: '价格追踪')` → `Navigator.push(WishlistPage)`；旧入口保留，不动 `main.dart`。

### 5.3 测试

见第 6 节。

## 6. 测试与验证

### 6.1 服务端 `server/scripts/check-prices.mts`

- 运行：`npx tsx server/scripts/check-prices.mts`（会 `mkdtemp` 临时 SQLite 库 + 注入 mock `fetch`/固定 `now`，不触碰真实库与网络）。**24 项全部通过（24 passed / 0 failed）**，覆盖：
  1. 价格史旧格式多形态 → 规范 `[{at,price,source,note?}]`，时间升序、非法值丢弃；
  2. 迁移 helper 输出规范 JSON 且幂等（旧条目一律带 `source`）；
  3. 价格校验：正数/金额四舍五入/来源枚举/时间规范化；
  4. 统计：当前价取最新一条、历史最低独立、目标价状态与缺口；
  5. `/api/wishlist` 写入 `barcode/price_source/target_price/旧格式 price_history_json`；
  6. `/api/prices/items` 返回当前价/历史最低/目标价状态；
  7. `POST /api/prices/record` 校验正数、来源枚举、item 存在性、时间格式；
  8. 目标价提醒：`价格 > 目标价` 不提醒；`<= 目标价` 提醒一次；重复记录不轰炸；
  9. 已读后不重复轰炸；修改目标价后新目标可再次提醒；
  10. 条码查询本地历史：仅当前成员自己的条目；规范化条码；
  11. 按条码记录价格：不带 `item_id` 用当前成员条码匹配；成员二无此条码不匹配；
  12. 删除记录：按 price / index 删除后重算当前价与历史最低；不存在 404；
  13. 旧价史落库迁移 `/api/prices/migrate-history` 规范化并幂等；
  14. `PATCH /api/prices/items/:id`：设置条码/目标价/清空目标价；非法值拒绝；
  15. 调价窗口估算：默认 10 个工作日（2026-12-11 起 → 12-25 生效，12-24 24 时开窗），明示估算；
  16. 油价多源：奇游成功不触达后续源；原始来源/名称/live 标记随结果返回；
  17. 奇游失败 → 油价查成功（表头映射解析 92/95/98/0、更新时间、下次调价提示）；
  18. 奇游+油价查失败 → 小熊油耗成功（92/95/0，无 98 不编造）；
  19. 全部实时源失败 → 静态兜底 `source=static / stale=true / 数据截至 2026-12-11`，不伪装实时；
  20. 旧调用/旧 mock（无 v1.6 元信息）`parseOilPrice` 仍正常，字段确定不为 `undefined`；
  21. 天气缓存：按城市 key 命中 TTL；不同城市互不串；刷新成功覆盖；
  22. 天气缓存：TTL 过期后上游失败 → 不覆盖旧缓存，返回旧值 `stale=true` + 旧抓取时间；超上限不再展示；
  23. 天气缓存：同 key 并发请求合并为一次上游调用（single-flight）；
  24. `GET /api/weather`：服务端缓存优先 + 兼容扁平字段 + 失败返回 stale 旧缓存；不泄露任何 key。
- 类型检查：`npx tsc --noEmit -p server/tsconfig.json` → exit 0。

### 6.2 Flutter 测试

- `app/test/price_tracking_test.dart`（25 项）：price_service 纯函数（价史旧格式解析/统计/来源/条码校验）、WishlistPage 组件（空态、列表展示历史最低与目标价、添加价格、目标价弹窗校验、条码入口本地历史、删除记录、提醒条已读、历史图表）、`oil_price_card` 来源标注/非实时提示/调价估算提示、`weather_service` 优先读服务端缓存、stale、降级旧直连、不泄露 key、以及「价格追踪入口」：ActionPage 工具条 `wishlist_price_tracking_entry` 可达并跳转 `WishlistPage`。
- 运行：
  - `flutter test --no-pub test/price_tracking_test.dart` → 25/25 passed；
  - `flutter test --no-pub test/price_tracking_test.dart test/home_compact_test.dart test/widget_test.dart test/home_layout_test.dart` → **57/57 passed**（修复了 weather_service 在测试环境挂起导致 home_compact 超时的问题）。
- `flutter analyze --no-pub lib/widgets/oil_price_card.dart lib/pages/wishlist_page.dart lib/pages/action_page.dart lib/services/price_service.dart lib/services/weather_service.dart test/price_tracking_test.dart` → 0 error / 0 warning；仅剩 3 条仓库既有风格 info（`package:flutter/material.dart` deprecated）。

## 7. 已知限制 / 未完成项

- 油价/天气实时源是第三方公开页面/接口，依赖对方 HTML 结构与可达性；解析失败会自动降级（油价到静态兜底、天气到旧直连/旧缓存），但不保证每次都有实时数据。静态兜底价格为内置参考（截至 2026-12-11），**不是实时价**。
- 调价窗口为「10 个工作日」估算（可配置 holidays/knownWindows/hint），不是官方公告，前端已标「估算」。
- 天气缓存为单进程内存缓存（单机 SQLite 语义下足够）；重启后首次请求回源。
- 截图识价依赖服务端已配置大模型；未配置时 `/api/prices/recognize` 返回 503 `llm_not_configured`。
- 扫码：因 `pubspec.yaml` 未包含 `mobile_scanner`，未引入新依赖，以条码输入代替相机扫码（接口已就绪，后续加依赖即可接相机）。
- 首页/其他页面的油价卡片与天气展示由既有 `oil_price_card.dart`、`weather_service.dart` 承担，本次未改 `main.dart`、`profile_page.dart`、`ai_chat_page.dart`。
