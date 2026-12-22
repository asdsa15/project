# 食材库存智能预警 + 购物清单联动（v1.6 增量）

> 范围：`pantry_items.min_qty` 低库存阈值、食材到期/低库存洞察、建议采购聚合、Flutter 库存预警页与「加入购物清单」离线写入。
> 不涉及：菜谱、周菜单、识图入库、购物清单本身的数据结构（仅复用现有 `shopping_items` 与 `addShoppingItem`）。

## 1. 功能

- **逐项洞察**：对每个未软删的库存食材给出 `status`（`expired` / `soon` / `fresh` / `no_expiry`）、`expiry_days`、`low_stock`、`risk`（0-100）。
- **汇总**：`summary = { total, expired, soon, low_stock }`。低库存与到期状态相互独立（同一食材可同时是「临期」和「低库存」），`total` 只统计可见且未删除的食材。
- **建议采购清单**：把「低库存」「已过期」「即将过期（≤3 天）且尚未标记消耗」的食材聚合为建议条目；同名（归一化后）合并、原因并集、建议数量相加。
- **服务端接口**：`GET /api/kitchen-insights`（只读洞察）、`POST /api/shopping/from-kitchen`（把建议写入家庭共享购物清单，幂等去重）。
- **Flutter 库存预警页**：厨房页 AppBar 新增入口（`kitchen_insights_entry`），打开 `PantryInsightsPage`：汇总卡、已过期/即将过期/低库存/其他食材分组、每项风险条、建议采购清单与「加入购物清单」按钮（直接调用 `AppState.addShoppingItem` 离线写入，SnackBar 提示，不弹对话框）。
- **食材表单**：新增「最低库存（可选）」输入框（`pantry-min-qty`）；`AppState.savePantryItem(item, {minQty})` 与 `buildPantryItemBody(..., minQty)` 支持可选 `min_qty`，旧调用不传时不带该键、服务端默认 0。

## 2. 口径（前后端一致）

后端 `server/src/lib/kitchen-insights.ts` 与前端 `app/lib/utils/kitchen_insights.dart` 为两份独立实现，但常量、公式、排序、归一化规则逐条对应，由各自测试锁定。

### 2.1 日期（北京时间）

- 「今天」按 UTC+8 计算：`todayYmdBeijing(now)`，UTC 16:00 即北京时间次日 00:00。
- 仅接受严格 `YYYY-MM-DD` 且为真实日历日（`2026-02-29` 非法、`2028-02-29` 合法）；`2026-1-5`、带时间后缀、空串、非字符串一律视为非法。
- 缺失或非法的 `expiry_date` → `status=no_expiry`、`expiry_days=null`、`risk=5`，不抛错、不崩溃。
- 天数差 `expiry_days = expiry - today`（纯日历日差，不受时区/夏令时影响）。

### 2.2 到期状态与风险分

| 条件 | status | expiry_days | risk |
| --- | --- | --- | --- |
| `expiry < today` | `expired` | 负数（如 -1） | `min(100, 90 + max(1, |expiry_days|))`，即昨天 91、前天 92、封顶 100 |
| `0 ≤ expiry_days ≤ 3` | `soon` | 0..3 | `80 - expiry_days * 5` → 80 / 75 / 70 / 65 |
| `expiry_days ≥ 4` | `fresh` | ≥4 | `max(10, 60 - (expiry_days - 4) * 2)` → 4 天 60、5 天 58 … 下限 10 |
| 缺失/非法 | `no_expiry` | `null` | 5 |

排序性质（确定性）：过期(≥91) > 临期(65..80) > 新鲜(10..60) > 无到期(5)；同一状态内越临近/越过期越高。`PANTRY_SOON_DAYS = 3`，`RISK_FRESH_FLOOR = 10`，`RISK_NO_EXPIRY = 5`。

### 2.3 数量解析与低库存

- `qty` 为自由文本。`parseQtyNumber` 安全提取**第一个正数**：支持全角数字与全角小数点（NFKC，如 `２个`→2、`１．５kg`→1.5），支持千分位逗号（`1,000g` → 1000），支持小数（`1.5kg` → 1.5）、前导 `+`、数字开头的区间（`2-3个` → 2）；取不到或 ≤0 返回 `null`。数字类型输入直接按有限正数处理。
- `extractQtyUnit`：提取该数字之后的首个字母/汉字/单位片段作为展示用单位（`500 g`→`g`、`1.5kg`→`kg`、`约 3 瓶`→`瓶`、`2个`→`个`），无单位或无法解析为 `null`。
- `min_qty REAL NOT NULL DEFAULT 0`：`0` 表示不启用低库存提醒。`normalizeMinQty` 仅接受有限正数（数字或数字字符串），负数、`NaN`、`Infinity`、乱码、空值一律归 0。
- `low_stock = min_qty > 0 && 当前数量可解析为正数 && 当前数量 < min_qty`。因此 **无法解析 / 为 0 / 为负的 qty 不算低库存**；等于阈值不算低库存；`qty` 原文单位保留不动。

### 2.4 建议采购聚合

- 进入建议的条件：`low_stock=true` 或 `status=expired` 或 `status=soon`。`fresh` 且不低库存、`no_expiry` 且不低库存的食材不进入。
- 单条建议数量 `suggested_qty`：
  - 低库存：`max(1, min_qty * 2 - 当前数量)`（中英一致；无当前数量时按 1 兜底）；
  - 非低库存（仅过期/临期）：`1`；
  - 结果规整为最多两位小数。
- 合并键：`normalizePantryName(name)` = NFKC 全角转半角 → 去首尾空白 → 连续空白折叠为一个空格 → 小写。空名/非字符串不产生合并键（仍按原逻辑独立成条或忽略）。
- 合并字段：`name` 取组内首条原始名（去首尾空白）；`suggested_qty` 组内相加；`reasons` 取并集且固定顺序 `expired, soon, low_stock`；`reason_labels` 对应中文 `已过期 / 即将过期 / 库存不足`；`item_ids` 合并来源食材 id；`source_count` 来源条数；`max_risk` 组内最大值；`unit` 取组内首个可解析单位；`qty_text = suggested_qty 格式化 + (unit ? ' ' + unit : '')`（如 `11 盒`、`14 个`、`4.5`、`1`）。
- 排序：`max_risk` 降序，同分按 `normalized_name` 码点升序（中英文均确定性）。
- 输出建议字段：`name, normalized_name, suggested_qty, unit, qty_text, reasons, reason_labels, item_ids, source_count, max_risk`。

## 3. 数据库与迁移

- `server/src/db/schema.sql`：`pantry_items` 建表列新增 `min_qty REAL NOT NULL DEFAULT 0`（位于 `qty` 之后）。
- `server/src/db/index.ts` `migrateExtraColumns()` 末尾追加幂等块：`PRAGMA table_info(pantry_items)` 已有该列则跳过；无该列则 `ALTER TABLE pantry_items ADD COLUMN min_qty REAL NOT NULL DEFAULT 0`；旧行自动回填 0，**不改动已有其它数据**；最小测试库缺 `pantry_items` 时跳过（建表时直接带列）。
- `server/src/lib/resources.ts`：`pantry-items.fields` 加入 `'min_qty'`（保留 `owner_id` 留痕字段），`PUT /api/pantry-items` 可写入/更新；未传时走默认 0。

## 4. 接口

### 4.1 `GET /api/kitchen-insights`

- 鉴权：走 `app.ts` 全局鉴权中间件，`req.member`；无 Key / 错误 Key → 401。只读，不写库。
- 可见性：通过 `listRows(RESOURCES['pantry-items'], req.member)` 分页取全部可见行（每页 2000，最多 25 页），并剔除 `deleted_at` 非空行——与 `GET /api/pantry-items` 完全同一套规则（见 §5）。
- Query：`today` 可选。缺省 → 当前北京时间日期；给了就必须是严格 `YYYY-MM-DD` 的真实日期（空串、带时间后缀、非字符串、非法日历日一律 400 `invalid_query`）。
- 200 响应：

```json
{
  "today": "2026-12-20",
  "items": [
    {
      "id": "...", "owner_id": "...", "name": "牛奶", "qty": "2盒", "min_qty": 5,
      "category": "乳品", "expiry_date": "2026-12-21", "location": "冷藏", "note": null,
      "created_at": "...", "updated_at": "...", "deleted_at": null, "change_seq": 1,
      "status": "soon", "expiry_days": 1, "low_stock": true, "risk": 75
    }
  ],
  "summary": { "total": 8, "expired": 1, "soon": 2, "low_stock": 5 },
  "shopping_suggestions": [
    {
      "name": "牛奶", "normalized_name": "牛奶", "suggested_qty": 11, "unit": "盒",
      "qty_text": "11 盒", "reasons": ["expired", "soon", "low_stock"],
      "reason_labels": ["已过期", "即将过期", "库存不足"],
      "item_ids": ["milk-a", "milk-b"], "source_count": 2, "max_risk": 92
    }
  ]
}
```

`items` 保留原始行全部字段，并追加 `status / expiry_days / low_stock / risk`（`min_qty` 为规整后的数字，旧行 0）。

### 4.2 `POST /api/shopping/from-kitchen`

- 鉴权：同全局中间件，401 不写库。
- 请求体（空对象合法，全部字段可选）：

```json
{ "today": "2026-12-20", "items": [{ "name": "牛奶", "qty": "11 盒" }] }
```

  - `today`：可选，规则同 GET，非法 → 400 `invalid_body`。
  - `items`：可选，传了就用传入条目（1..100 条，`name` 去空白后 1..200 字符，`qty` 可为字符串 ≤30、有限数字或空）；不传则使用 `GET /api/kitchen-insights` 同口径计算出的 `shopping_suggestions`（`name` + `qty_text`）。`items: []`、缺失/非法 `name`、非数组、超限均 400 `invalid_body` 且不写入任何行。
  - 其它未知字段被忽略（zod 默认剥离），请求体里的 `owner_id` 等不会被采纳。
- 写入：家庭共享 `shopping_items` 表，列 `id(randomUUID), owner_id(req.member.id 强制), title, qty, added_by(req.member.name), is_done=0, source_recipe_id=NULL, from_pantry=1, created_at, updated_at`；整个写入在一个事务里。
- 幂等/去重：与 `lib/kitchen.ts addMissingToShopping` 同口径——只和 `deleted_at IS NULL AND is_done = 0` 的现有购物项比较，用 `normIngredient` 与 `canonIngredient`（食材别名表）名称判重；同名（含大小写/空白差异、别名等价）跳过并记入 `skipped`；同批内重复也只写一条。已完成或已软删的购物项不阻塞再次加入。
- 200 响应：

```json
{
  "today": "2026-12-20",
  "added": [{ "id": "...", "title": "牛奶", "qty": "11 盒" }],
  "skipped": [{ "title": "牛奶", "reason": "already_in_shopping" }],
  "added_count": 1,
  "skipped_count": 0
}
```

- 不修改任何 `pantry_items` 行（POST 后 GET 洞察结果不变）。
- Flutter 前端**不调用**该端点：页面「加入购物清单」走 `AppState.addShoppingItem` 的现有离线乐观写入/同步链路。该端点供 MCP/外部集成或后续服务端一键导入使用。

## 5. 权限与可见性（与初始预期的差异，需 lead 知悉）

任务说明中写明「owner_id 私有、仅本人」，但实际 `server/src/lib/resources.ts` 中 `pantry-items` 与 `shopping-items` 均为 `visibility: 'shared'`（家庭共享，`owner_id` 仅记录创建人留痕）。按「先读 resources.ts 与其它 routes 确认写法」「沿用现有权限风格」的要求：

- `GET /api/kitchen-insights` 使用 `listRows(def, member)`，与 `GET /api/pantry-items` 返回完全相同的可见集合：同一家庭的成员都能看到双方录入的食材（含双方 `owner_id` 的行），并同样看不到软删行。
- `POST /api/shopping/from-kitchen` 写入共享购物表，`owner_id` 强制为调用者 `req.member.id`（请求体无法伪造），`added_by` 为调用者姓名；其它成员在 `GET /api/shopping` 中可见。
- 本增量**没有**把 `pantry-items` 改成按 `owner_id` 私有隔离；若产品要求强私有，应单独调整 `resources.ts` 的 visibility（会影响现有厨房页的共享语义），不属于本次最小改动。

## 6. Flutter 实现

### 6.1 纯逻辑 `app/lib/utils/kitchen_insights.dart`

与后端同名的常量与函数：`kPantrySoonDays / kRiskNoExpiry / kRiskFreshFloor`；`kPantryStatusExpired/Soon/Fresh/NoExpiry`；`kReasonExpired/Soon/LowStock`；`todayYmdBeijing()`、`normalizeYmd()`、`diffDaysYmd()`、`resolveTodayYmd()`、`parseQtyNumber()`、`extractQtyUnit()`、`normalizeMinQty()`、`evaluateLowStock()`、`formatQtyNumber()`、`expiryRisk()`、`classifyExpiry()`、`normalizePantryName()`、`computePantryItem()`、`suggestedQtyForItem()`、`buildShoppingSuggestions()`、`computeKitchenInsights(rows,{today})`（返回 `{today, items, summary, shopping_suggestions}`）、`isPantryRowDeleted()`。不依赖 Flutter，可独立单测。

### 6.2 页面 `app/lib/pages/pantry_insights_page.dart`

- 构造：`PantryInsightsPage({required AppState state, String? today})`；`today` 为空时使用 `todayYmdBeijing()`。
- 首帧 `_loading=true` 显示骨架（key `pantry-insights-loading`），post-frame 后展示；同时 `state.isSyncing` 时也显示骨架；`AnimatedBuilder` 监听 `AppState`，食材变化即时重算；过滤 `isPantryRowDeleted` 后调用 `computeKitchenInsights`。
- 内容自上而下：`AppSummaryStrip`（key `pantry-insights-summary`，食材/已过期/临期/低库存）→ 统计日说明（`统计日 <today>（北京时间）· 临期阈值 3 天以内 · 风险分 0-100`）→ 空态卡（`pantry-insights-empty`，标题「还没有库存食材」，动作「返回库存」）或状态良好卡（`pantry-insights-all-good`）→ 分组（`pantry-insights-section-expired/soon/low/others`，标题 `已过期 · n`、`即将过期（3 天内） · n`、`低库存 · n`、`其他食材 · n`；低库存分组只列非过期/非临期的低库存项，避免重复展示）→ 建议采购清单。
- 每个食材卡片 key `pantry-insight-item-<id>`，含 `status` 标签、数量、到期信息、低库存提示与风险条 `LinearProgressIndicator`（key `pantry-risk-bar-<id>`，`value = risk / 100`）及 `risk/100` 数值。
- 建议采购：标题「建议采购清单」+ 右侧 `n 项`（key `pantry-insights-suggestion-count`）；无建议时显示「暂无需要采购的食材。」（`pantry-insights-suggestions-empty`）；每张建议卡 key `pantry-suggestion-<normalized_name>`，显示 `建议采购 <qty_text>`、原因标签、来源条数，以及 `FilledButton.tonalIcon`（key `pantry-suggestion-add-<normalized_name>`，文案「加入购物清单」）。
- 点击「加入购物清单」：`await _state.addShoppingItem(name, qty: qty_text)` → 成功 SnackBar「已将「<name> <qty_text>」加入购物清单」，按钮变为禁用「已加入」（同一次页面访问内不重复加入同一建议）；失败 SnackBar「加入购物清单失败：<错误>」，按钮保持可重试。不弹 AlertDialog。
- AppBar 刷新按钮 key `pantry-insights-refresh` → `state.syncAll()`；列表 `ListView` key `pantry-insights-list` 包 `RefreshIndicator`；卡片内 `LayoutBuilder`，窄宽度（<250 逻辑像素）转纵向布局防溢出。
- 无新依赖，全部使用现有 `lib/widgets/common/*` 与 `lib/theme/tokens.dart` 主题组件/常量。

### 6.3 既有文件改动

- `app/lib/utils/kitchen.dart`：`buildPantryItemBody` 增加可选 `dynamic minQty`（接受 num 或数字字符串），仅当非空时输出 `'min_qty': normalizeMinQty(minQty)`；旧调用结果不变。
- `app/lib/services/app_state.dart`：`savePantryItem(Map item, {num? minQty})`，若传了 `minQty` 或 `item['min_qty']` 非空则规整后写入 `row['min_qty']`，仍走原有 `_optimisticUpsert('pantry-items', row)` 离线/同步路径。
- `app/lib/pages/kitchen_page.dart`：AppBar `actions` 最前新增 `IconButton`（key `kitchen_insights_entry`，tooltip/语义「库存预警」，图标 `Icons.notifications_active_outlined`）→ `Navigator.push(PantryInsightsPage(state: _state))`；`_PantryFormSheet` 增加 `_minQty` 控制器（编辑时用 `formatQtyNumber(normalizeMinQty(...))` 回填，旧数据 0 显示为空），在数量/到期行后插入输入框 key `pantry-min-qty`（label「最低库存（可选）」），校验：留空或 0 合法；非数字、负数、≤0 提示「请输入大于 0 的数字（可留空）」并阻止保存；保存时 `minQty: double.tryParse(...) ?? 0`。
- `app/test/kitchen_test.dart`：仅同步 `_FakeAppState.savePantryItem` override 签名（增加 `{num? minQty}`），否则 `implements/extends` 编译失败；测试断言未改。

## 7. 兼容性

- 旧客户端不传 `min_qty`：服务端默认 0，不触发低库存；响应中新增字段为增量，旧客户端忽略即可。
- 旧库升级：`migrateExtraColumns()` 幂等补列，旧行 `min_qty=0`，其它列与 `change_seq` 不变。
- 新增路由为独立路径，不改变 `GET /api/pantry-items`、`PUT /api/pantry-items`、`GET /api/shopping` 行为。
- Flutter：旧 `buildPantryItemBody` / `savePantryItem` 调用签名兼容；`PantryInsightsPage` 为新增页面；`kitchen_test.dart` 原断言全部通过。
- 新逻辑对非法日期、非数字数量、`NaN` 等异常输入均兜底不抛错；服务端 `today` 非法返回 400 而非 500。

## 8. 限制

- `qty` 是自由文本，数字提取基于「第一个正数」启发式：`半块`、`适量` 等无数字文本无法参与低库存判断（按需求不算低库存）；混合单位（`1箱+2盒`）只取第一个数字与第一个单位，不做单位换算。
- 同名合并只做名称归一化（全角/大小写/空白），不做语义同义词合并（如「番茄」与「西红柿」仍为两条；购物端 POST 去重才使用食材别名表）。
- 「已过期/即将过期未消耗」没有独立消耗记录，建议清单以库存中仍有该食材（未软删）为准；加入购物清单后不会自动扣减库存，也不从建议中消失（同一页面内按钮置灰防重复点击，重新进入页面后由购物清单侧去重）。
- 风险分为确定性启发式（见 §2.2），不是保质期概率模型；同一 `today` 下输出完全确定。
- 页面「加入购物清单」依赖现有离线同步链路把 `shopping_items` 推送到服务端；离线期间为本地乐观写入，多端并发下的最终去重由服务端同步策略决定（本次未改同步层）。
- `POST /api/shopping/from-kitchen` 本次仅提供服务端能力与自动化测试，Flutter 未接入该端点。
- Flutter 相关验证均为 `flutter test` 组件/纯逻辑测试，未在真机/模拟器上做人工视觉验收，也未截图验证窄屏美学细节（仅验证 320 宽无溢出异常）。

## 9. 验证命令与结果（2026-12-20，本机 Windows）

| 命令 | 结果 |
| --- | --- |
| `npx tsx server/scripts/check-kitchen-insights.mts`（工作目录 `D:\AI AL\lifeos`） | **exit 0**；`=== 结果：41 项通过，0 项失败 ===`（见下方覆盖） |
| `npx tsc --noEmit -p server/tsconfig.json` | **exit 2；13 个错误，全部在他人范围**：`server/src/lib/sensitive-docs.ts` 6 个（207/208/282 行）、`server/src/lib/vault-crypto.ts` 7 个（180/191/192/198/199/200 行）；过滤 `kitchen / resources.ts / db/index.ts / app.ts` 无任何错误行。本次新增/修改的服务端文件自身无类型错误（tsx 检查脚本可加载执行全部路由）。 |
| `flutter test --no-pub test/kitchen_insights_test.dart`（工作目录 `D:\AI AL\lifeos\app`） | **exit 0；+25: All tests passed!**（17 个纯逻辑 + 8 个 widget/集成） |
| `flutter test --no-pub test/kitchen_insights_test.dart test/kitchen_test.dart test/widget_test.dart` | **exit 0；+47: All tests passed!**（新测试 25 项 + `kitchen_test.dart` 21 项 + `widget_test.dart` 1 项，共 47） |

`server/scripts/check-kitchen-insights.mts` 覆盖（临时 SQLite，不碰真实库）：

1. 数量解析：整数/小数/千分位/全角/前导正号/区间首数/无法解析/0/负/空/数字类型/单位提取。
2. 日期边界：北京时间 UTC+8 跨日（15:59 vs 16:00 UTC）；`normalizeYmd` 严格性与闰年；0/3 天 `soon`、4 天 `fresh`、昨天 `expired`；非法日期兜底；风险分精确值与排序、封顶。
3. 低库存：`min_qty` 规整；`min>0` 且当前为正数且小于阈值才算；等于阈值不算；无法解析/0/负不算；`computePantryItem` 保留原字段。
4. 建议聚合：单条数量公式；入列条件；同名（空白/大小写/全角）合并、原因并集、数量相加、`item_ids`、`max_risk`；排序与确定性；汇总计数；软删排除。
5. 数据库：schema 新建库 `min_qty REAL NOT NULL DEFAULT 0`；旧库删列后 `migrateExtraColumns()` 补列、历史行保留且回填 0；再次迁移幂等、不覆盖已有值、行数不变。
6. 资源层：`resources.ts` `pantry-items.fields` 含 `min_qty`；`PUT /api/pantry-items` 写入 `min_qty=3` 落库、缺省写入落 0。
7. `GET /api/kitchen-insights`：无 Key/错误 Key → 401 且不写库；管理员 200、`today` 回显、12 项（软删排除）、原字段完整；逐项边界；汇总 `{total:12, expired:1, soon:4, low_stock:5}`；第二成员与管理员看到同一批 shared 食材（含双方 owner 记录）；`today` 非法值全部 400 `invalid_query`；建议 7 条、按 `max_risk` 降序、牛奶合并 `8+3=11 盒` 且原因并集。
8. `POST /api/shopping/from-kitchen`：401 不写库；非法 body/items/today → 400 不写入；默认写 7 条共享购物项（`owner_id=管理员`、`added_by=管理员姓名`、`from_pantry=1`、`is_done=0`、`source_recipe_id=NULL`）；再次 POST → `added_count=0, skipped_count=7`；显式 `items` 与已有未完成项同名跳过、批内去重、新名称写入、`qty` 文本/数字规整；已完成/已软删购物项不阻塞；第二成员写入 `owner_id` 强制为调用者（伪造无效）；POST 后 GET 洞察不变。

`app/test/kitchen_insights_test.dart` 覆盖：

- 纯逻辑 17 项：数量解析/单位/`normalizeMinQty`/低库存判定/`formatQtyNumber`；`todayYmdBeijing` 跨日边界、`normalizeYmd`、`classifyExpiry` 0/3/4 天与非法日期、风险排序与封顶、`diffDaysYmd` 跨年闰年；建议数量公式、`normalizePantryName`、`computeKitchenInsights`（8 行样例：summary `{total:8, expired:1, soon:2, low_stock:5}`，建议顺序 `['牛奶','面包','ＭＩＬＫ','鸡蛋']` 风险 `[92,65,10,5]`，牛奶 `11 盒` 原因 `[expired, soon, low_stock]`、鸡蛋 `14 个`、面包 `1 个`、`milk` 合并 `4.5` 无单位）、空列表/无风险/非法 `today` 回退、`isPantryRowDeleted`、`buildPantryItemBody` 不带/带 `min_qty`。
- Widget 8 项：加载骨架 → 汇总卡/分组/风险条（0.92/0.75/0.05）/建议/软删不渲染；点击加入调用 `addShoppingItem('牛奶','11 盒')` + SnackBar + 按钮「已加入」禁用 + 再点鸡蛋 `('鸡蛋','14 个')`；`addShoppingItem` 抛错 SnackBar「加入购物清单失败：磁盘已满」且可重试；空态（仅空态卡片、不渲染建议区）；全部新鲜/充足显示状态良好；320×640 窄屏滚动、加入、滚到底部均不溢出；厨房页入口 `kitchen_insights_entry` 打开 `PantryInsightsPage`；编辑食材表单回填 `5` → 输 `abc` 校验文案「请输入大于 0 的数字（可留空）」不保存 → 输 `3.5` 保存提交 `min_qty == 3.5`。

测试环境注意：两个 widget 测试需较大的测试视口（420×3200 / 420×1600）才能一屏构建 `ListView` 懒加载的全部卡片；320×640 窄屏测试通过 `scrollUntilVisible` 验证滚动与布局。

## 10. 文件清单

新增：

- `server/src/lib/kitchen-insights.ts`
- `server/src/routes/kitchen-insights.ts`
- `server/scripts/check-kitchen-insights.mts`
- `app/lib/utils/kitchen_insights.dart`
- `app/lib/pages/pantry_insights_page.dart`
- `app/test/kitchen_insights_test.dart`
- `docs/v16/kitchen-insights.md`（本文档）

修改（均为最小 hunk）：

- `server/src/db/schema.sql`（`pantry_items.min_qty` 列）
- `server/src/db/index.ts`（`migrateExtraColumns()` 末尾幂等块）
- `server/src/lib/resources.ts`（`pantry-items.fields` 加 `min_qty`）
- `server/src/app.ts`（import + `registerKitchenInsightsRoutes(app)` 一行）
- `app/lib/utils/kitchen.dart`（`buildPantryItemBody` 可选 `minQty`）
- `app/lib/services/app_state.dart`（`savePantryItem` 可选 `minQty` 与规整）
- `app/lib/pages/kitchen_page.dart`（AppBar 入口、表单「最低库存」字段与校验）
- `app/test/kitchen_test.dart`（仅 `_FakeAppState.savePantryItem` override 签名同步）
