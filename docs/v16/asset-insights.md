# v1.6 大件资产折旧方法 + 保修/到期提醒

> 范围：`assets` 资源增量（折旧方法、保修到期日/提前提醒天数/备注）、只读洞察接口 `GET /api/asset-insights`、Flutter 折旧页与 `AppState.addAsset`。不改动其它资源与页面。

## 1. 功能

### 1.1 折旧方法（服务端 `server/src/lib/asset-insights.ts`，前端 `app/lib/utils/asset_insights.dart`，两端同口径）

| 方法 key | 中文名 | 规则 |
| --- | --- | --- |
| `straight_line` | 直线法 | 每月 = `round2((原价 − 残值) / 寿命月数)`；最后一个月吸收分位尾差，期末账面恰为残值。 |
| `double_declining` | 双倍余额递减法 | 月折旧率 = `2 / 寿命月数`；每月按 `round2(月初账面净值 × 月率)` 计提，且不超过「剩余可折旧额」；从某月起若直线摊销额 `剩余可折旧额 / 剩余月数` 大于当月双倍余额额，则切换为直线摊销；最后一个月提完剩余可折旧额，期末账面恰为残值。 |
| `sum_of_years` | 年数总和法 | 按年权重「剩余年数 / 年数总和」分摊可折旧额，再均分到该年各月。寿命为整年时权重为 `n : n-1 : … : 1`（如 5 年 = 5:4:3:2:1，每月 150/120/90/60/30 对应 6000/残值 600/60 月）。寿命不是 12 的整数倍时，最后不足一年的月数作为一个独立年桶，权重 = `剩余年数 / 该桶月数`，保证年权重递减、权重总和不变（如 30 个月 = 2.5 年：2.5 : 1.5 : 0.5，最后 6 个月均摊 0.5）。最后一个月吸收分位尾差。 |

- 输入：`purchase_price`（原价）、`purchase_date`（启用/购入日期 `YYYY-MM-DD`）、`useful_life_months`（寿命月数）、`salvage_value`（残值）、`depreciation_method`、评估日 `today`（缺省=当前日期；服务端缺省为北京时间 `Asia/Shanghai` 日期）。
- 输出（`DepreciationResult`，见 §2）：月度折旧计划 `schedule`（每项 `month, period, opening_value, depreciation, accumulated_depreciation, closing_value`）以及 `current_book_value`（当前账面净值）、`accumulated_depreciation`（累计折旧）、`this_month_depreciation`（本月折旧）、`months_elapsed / months_remaining`、`progress`（0..1）、`days_used`、`daily_cost`（日均成本，沿用旧页面口径 `(原价 − 残值) / 已持有天数`，天数钳制在 `1..36500`）、`warnings`。
- 计提节奏：**按整月计提**，购入当月即第 1 个折旧月（`period` = 购入月 + offset）；`months_elapsed = clamp((评估年-购入年)×12 + (评估月-购入月), 0, 寿命)`；已提月份 = 计划前 `months_elapsed` 项之和；`this_month_depreciation = schedule[months_elapsed].depreciation`（未开始或已提完为 0）。
- 通用不变量（两端测试均覆盖）：`schedule.length == 有效寿命月数`；每月折旧 ≥ 0；`closing_value` 逐月不增且恒 ≥ 残值；最后一个月 `closing_value == 残值`；`累计 + 账面 == 原价`；同输入结果完全确定（纯函数，不读系统时间以外的状态）。
- 舍入：`round2(x) = Math.round((x + 2.22e-16) × 100) / 100`（Dart 同式），消除 -0。

### 1.2 输入边界（安全且确定性，不抛异常）

| 情形 | 处理 |
| --- | --- |
| 寿命月数 ≤ 0 / 非数 | 视为 0：`schedule = []`、`started` 视日期而定但累计=0、本月=0、账面=原价；`warnings` 含 `invalid_life`。非整数向下取整（`floor`）。 |
| 寿命月数缺失/空 | 视为 0，同上；`warnings` 含 `missing_life`（不标 `invalid_life`）。 |
| 残值 < 0 | 夹取为 0，`warnings` 含 `salvage_clamped`。 |
| 残值 > 原价 | 夹取为原价（可折旧额=0，计划全 0，账面=原价），`warnings` 含 `salvage_clamped`。 |
| 残值缺失 | 默认 0（旧数据兼容）。 |
| 原价 ≤ 0 或非数 | 视为 0，`warnings` 含 `invalid_price`。 |
| 购入日期晚于评估日（日期超前） | 未开始：`started=false`、累计 0、本月 0、账面=原价；`schedule` 仍按购入月起算完整计划；`warnings` 含 `future_purchase_date`。 |
| 购入日期非法/缺失 | `schedule = []`、未开始、账面=原价、`days_used=1`、`purchase_date=''`；`warnings` 含 `invalid_purchase_date`。 |
| 购入日期带时间后缀（ISO） | 取前 10 位按 `YYYY-MM-DD` 解析。 |
| 方法缺失/空 | 回退 `straight_line`，不标警告（`method_fallback=false`）。 |
| 方法非法（含大小写/空白不匹配） | 回退 `straight_line`，`method_fallback=true`，`requested_method` 保留原值，`warnings` 含 `invalid_method`。 |
| 评估日 `today` 非法（库函数层） | 回退到 `now`（或当前日期）。路由层对 `today` 查询参数严格校验，非法直接 400（见 §2）。 |

### 1.3 保修 / 到期状态

输入：`warranty_expiry`（保修到期日 `YYYY-MM-DD`，可空）、`warranty_remind_days`（提前提醒天数，默认 30）、评估日。输出 `WarrantyResult`：`status, expiry, remind_days, days_remaining, days_overdue, label`。

| status | 中文（pill） | 条件 | days_remaining / days_overdue |
| --- | --- | --- | --- |
| `none` | 无保修 | `warranty_expiry` 缺失/空/非法日期 | 均为 `null` |
| `expired` | 已过期 | 到期日 < 今天（`diff < 0`） | 负数 / `-diff` |
| `upcoming` | 即将到期 | `0 ≤ diff ≤ N`（含今天到期 `diff=0`） | `diff` / 0 |
| `ok` | 保修中 | `diff > N` | `diff` / 0 |

- `diff` = 到期日 − 今天（自然日，按 UTC 日期序数相减，跨年/闰年安全）。
- `N = normalizeRemindDays(warranty_remind_days)`：空/非数 → 默认 30；负数 → 0；小数向下取整；数字字符串可用。因此 `N=0` 时只有今天到期的资产是 `upcoming`。
- `warranty_notes` 去掉首尾空白，空串视为 `null`。

### 1.4 Flutter 端（`app/`）

- `app/lib/utils/asset_insights.dart`：与服务端同口径的纯逻辑库。`computeAssetDepreciation(...)`、`computeWarrantyStatus(...)`、`computeAssetInsight(...)`、`computeAssetInsightFromRow(Map<String,dynamic> row, {today, now})`（直接吃 `AppState.assets` 的 snake_case 行，旧行缺新列自动默认）；常量 `kDepreciationMethods / kDepreciationMethodLabels / kWarrantyStatusLabels / kDefaultDepreciationMethod / kDefaultWarrantyRemindDays`；`normalizeAssetYmd / resolveAssetTodayYmd / normalizeWarrantyRemindDays / roundAssetMoney`。
- `app/lib/services/app_state.dart`：`addAsset` 增加可选命名参数 `depreciationMethod = 'straight_line'`、`warrantyExpiry`、`warrantyRemindDays`、`warrantyNotes`，写入 `_optimisticUpsert('assets', …)` 的离线行（新键仅在非空时写入）；已有调用方不受影响。
- `app/lib/pages/assets_depreciation_page.dart`：
  - 新增弹窗（沿用原有 AlertDialog，不加新弹窗）追加：`折旧方法` 下拉（直线法 / 双倍余额递减法 / 年数总和法，中文标签）；`保修到期日（可选，YYYY-MM-DD）`；`保修提前提醒天数（可选，默认 30）`；`保修备注（可选）`。到期日留空 = 无保修；填了但格式非法会 SnackBar 提示并中止保存，不静默丢弃。
  - 列表：顶部汇总卡在原「大件总投入 / 当前合计日均成本」基础上增加「当前账面净值合计 / 累计已折旧」，以及「保修即将到期或已过期 N 项」提示（仅 N>0 时显示）。
  - 每张资产卡：标题 `名称 · ¥原价` + 删除按钮；保修状态 pill（`即将到期 · 剩 N 天` / `即将到期 · 今天到期` / `已过期 · 已过 N 天` / `保修中 · 剩 N 天` / `无保修`，配色取主题容器色适配深浅色）；`方法 · 购于 日期（已用 N 天）`；`当前净值 ¥… · 已折旧 ¥… · 日均 ¥…/天`；`本月折旧 ¥… · 已提 …% · 保修至 日期`；有备注时显示 `保修备注：…`。
  - 不引入新依赖；`assets_page.dart` 未改动（不涉及冲突）。

## 2. 接口

### 2.1 `GET /api/asset-insights`

- 鉴权：沿用 `app.ts` 全局 `onRequest` 鉴权钩子（未登录 → 401，未授权成员按现有规则处理）。
- 可见性：内部调用 `listRows(findResource('assets'), req.member, { includeDeleted: false })`，与 `GET /api/assets` 完全同一套规则。`assets` 当前为 `visibility: 'shared'` → 同一租户/家庭内所有已登录成员均可见，不接收 `owner` 参数；软删除（`deleted_at` 非空）资产排除。若后续资源可见性改为 owner 级，本接口自动随之收窄。每次按 2000 条分页取完（最多 25 页）。
- 查询参数：`today`（可选，严格 `YYYY-MM-DD` 有效日期）。缺省/空串 = 服务端当前北京时间日期；非法格式或无效日期 → `400 { error: 'invalid_query' }`。
- 200 响应结构（字段为 snake_case，与库表列一致）：

```jsonc
{
  "as_of": "2026-12-20",            // 本次计算采用的评估日
  "count": 2,
  "assets": [
    {
      // …原始 assets 行字段（id、name、purchase_price、purchase_date、useful_life_months、salvage_value、status 等）原样保留，便于旧客户端
      "depreciation_method": "double_declining",   // 规整后的实际方法
      "purchase_date": "2026-01-15",               // 规整后；非法为 null
      "warranty_expiry": "2026-12-01",             // 规整后；无保修/非法为 null
      "warranty_remind_days": 30,                  // 规整后的提醒天数
      "warranty_notes": "延保到门店",              // trim 后；空为 null
      "warranty_status": "expired",                // upcoming | expired | ok | none
      "depreciation": {
        "method": "double_declining",
        "requested_method": "double_declining",
        "method_fallback": false,
        "purchase_price": 12000,
        "salvage_value": 1000,
        "useful_life_months": 36,
        "purchase_date": "2026-01-15",
        "as_of": "2026-12-20",
        "started": true,
        "months_elapsed": 11,
        "months_remaining": 25,
        "total_depreciable": 11000,
        "accumulated_depreciation": 5600.86,
        "current_book_value": 6399.14,
        "this_month_depreciation": 355.51,
        "progress": 0.509169,
        "days_used": 339,
        "daily_cost": 32.45,
        "schedule": [
          { "month": 1, "period": "2026-01", "opening_value": 12000, "depreciation": 666.67, "accumulated_depreciation": 666.67, "closing_value": 11333.33 }
          // … 长度 = useful_life_months
        ],
        "warnings": []
      },
      "warranty": {
        "status": "expired",
        "expiry": "2026-12-01",
        "remind_days": 30,
        "days_remaining": -19,
        "days_overdue": 19,
        "label": "已过期"
      }
    }
  ],
  "summary": {
    "total_purchase_price": 0,               // 以下合计均按分四舍五入（round2）
    "total_current_book_value": 0,
    "total_accumulated_depreciation": 0,
    "total_this_month_depreciation": 0,
    "total_daily_cost": 0,
    "by_method": { "straight_line": 0, "double_declining": 2, "sum_of_years": 0 },
    "warranty": { "upcoming": 0, "expired": 1, "ok": 1, "none": 0 },
    "reminders": [
      // 仅 upcoming / expired，按 days_remaining 升序（已过期负数在前 → 即将到期剩得少的在前），相同天数按名称稳定排序
      { "id": "…", "name": "…", "status": "expired", "expiry": "2026-12-01", "days_remaining": -19, "days_overdue": 19, "warranty_notes": "延保到门店" }
    ]
  }
}
```

> 示例数值由 `computeAssetInsight({purchase_price:12000, purchase_date:'2026-01-15', useful_life_months:36, salvage_value:1000, depreciation_method:'double_declining', warranty_expiry:'2026-12-01', warranty_remind_days:30, warranty_notes:'延保到门店', today:'2026-12-20'})` 实际运行得到（`accumulated=5600.86, book=6399.14, this_month=355.51, progress=0.509169, days_used=339, daily_cost=32.45`）；其余断言以 `scripts/check-asset-insights.mts` 为准。合计字段为逐项四舍五入后按分累加再 round2，与逐项界面展示一致。

### 2.2 资源层写入（既有接口的增量，无新写接口）

- `PUT /api/assets`（及既有批量同步接口）通过 `resources.ts` 的 `assets.fields` 白名单接受四个新字段：`depreciation_method`、`warranty_expiry`、`warranty_remind_days`、`warranty_notes`。
- `assets.enums.depreciation_method = ['straight_line', 'double_declining', 'sum_of_years']`：写入非法方法会被资源层枚举校验拒绝（错误码沿用现有资源校验风格）；缺省/省略时由 DB 默认值回填 `straight_line` 和 `30`。
- `GET /api/assets` 与其它读取接口原样返回新列；旧客户端忽略未知列即可。

## 3. 兼容 / 迁移

- `server/src/db/schema.sql`：`CREATE TABLE assets` 增加四列（`depreciation_method TEXT DEFAULT 'straight_line'`、`warranty_expiry TEXT`、`warranty_remind_days INTEGER DEFAULT 30`、`warranty_notes TEXT`），新库直接带列。
- `server/src/db/index.ts` 的 `migrateExtraColumns()` 末尾（`wishlist_items` 块之后）追加 `assets` 块：`PRAGMA table_info(assets)` 逐列检查、缺哪列 `ALTER TABLE assets ADD COLUMN …`，包在 `try/catch` 中；缺 `assets` 表的最小测试库跳过，由 `schema.sql` 新建时带列。全部 `IF` 幂等，可重复执行；不触碰既有列、不重建表、不改其它迁移块。
- 旧数据兼容：SQLite `ADD COLUMN … DEFAULT` 会让旧行在读取时得到 `straight_line` / `30`（`warranty_expiry`、`warranty_notes` 为 NULL）；计算层对缺失/空/非法值的默认回退（方法→直线法、残值→0、提醒天数→30、无到期日→`none`）与 DB 默认值一致，因此迁移前后旧资产结果不变（旧页面复算的直线法数值保持不变）。
- Flutter 端 `computeAssetInsightFromRow` 与 `addAsset` 的可选参数保证旧调用方与离线缓存里没有新键的行照常工作；新字段随 outbox upsert 同步到服务端。
- 回滚/降级：新列均为可空或带默认值、不影响旧查询 `SELECT *` 的消费方；旧服务端二进制不认识新列时仍能按既有字段读写（前端离线行携带的多余键在旧版资源层会被忽略，但本任务不涉及版本回滚操作）。

## 4. 已知限制

1. **整月计提，不按天切分**：购入当月即按第 1 个折旧月计提整月；不处理当月处置/出售的中止计提与处置损益。`status`（active/retired/sold）不影响洞察计算，停用/出售资产仍按计划展示折旧与保修，需业务侧自行忽略。
2. **双倍余额递减的切换规则**：采用「当月直线摊销额高于双倍余额额即切换」；不是所有口径都要求的「最后两年改直线」写法，但由不变量（逐月递减、不超剩余可折旧额、期末恰为残值）约束；不提供税务折旧年限/最低年限校验，也不支持年数总和法的「不超税法年限」限制，仅作个人资产账面参考。
3. **不足整年的年数总和**：最后不足一年的月数合并为一个权重桶（权重 = 剩余年数/桶月数），是一种工程化处理，与非整除寿命下的准则细则可能有尾差。
4. **四舍五入**：月度折旧按分四舍五入，尾差集中在最后一个月；中间月份的累计值与数学精确值可能相差几分钱以内。
5. **评估日来源不同**：服务端缺省用北京时间日期；Flutter 页面用设备本地日期（`DateTime.now()`），跨时区设备或临近零点可能与服务端 `as_of` 差一天；页面也可显式传 `today/now` 以便测试。
6. **前端未调用洞察接口**：折旧页在本地用同一套纯函数从 `AppState.assets` 计算（离线可用），没有请求 `/api/asset-insights`；服务端接口主要供未来的汇总/推送/外部客户端使用。两端公式一致由两端各自的测试保证，没有共享代码生成。
7. **无主动通知**：保修「即将到期/已过期」目前只在折旧页 pill 与顶部提示中展示，没有本地推送、系统日历或后台定时任务；页面重建时才按当天日期重算。
8. **列表上限**：`/api/asset-insights` 每次最多读取 2000 × 25 = 50,000 条资产，超出部分静默截断；无分页参数（家庭数据量足够）。
9. **`assets_page.dart` 未改动**：其他资产视图（如家庭账单、证件到期页）不展示本次的保修 pill；只在「大件资产折旧」页展示。
10. **无新依赖**：未新增 npm/pub 包；服务端运行沿用 `tsx`，Flutter 端只用 SDK 自带 Material 组件。

## 5. 改动文件清单

| 文件 | 类型 | 说明 |
| --- | --- | --- |
| `server/src/lib/asset-insights.ts` | 新增 | 折旧三方法 + 保修状态 + 组合洞察纯函数（`DEPRECIATION_METHODS / computeDepreciation / computeWarrantyStatus / computeAssetInsight / normalizeDepreciationMethod / normalizeRemindDays / parseYmd / normalizeYmd / resolveTodayYmd / todayYmdShanghai / round2`）。 |
| `server/src/routes/asset-insights.ts` | 新增 | `registerAssetInsightsRoutes(app)`：`GET /api/asset-insights`。 |
| `server/src/app.ts` | 修改 | 顶部 import（第 25 行）+ 注册一行 `registerAssetInsightsRoutes(app);`（第 481 行）。 |
| `server/src/db/schema.sql` | 修改 | `assets` 建表加 4 列（第 139–142 行）。 |
| `server/src/db/index.ts` | 修改 | `migrateExtraColumns()` 末尾追加 `assets` 幂等补列块（第 612–631 行）。 |
| `server/src/lib/resources.ts` | 修改 | `assets.fields` 加 4 列（第 117 行）；`enums.depreciation_method`（第 122 行）。 |
| `server/scripts/check-asset-insights.mts` | 新增 | 离线验收脚本：70 条断言（纯函数、迁移、资源写入、路由）。 |
| `app/lib/utils/asset_insights.dart` | 新增 | Flutter 纯逻辑库（与后端同口径）。 |
| `app/test/asset_insights_test.dart` | 新增 | 43 个纯逻辑测试。 |
| `app/lib/services/app_state.dart` | 修改 | `addAsset` 增加 4 个可选命名参数并写入离线行（最小 hunk）。 |
| `app/lib/pages/assets_depreciation_page.dart` | 修改 | 新增表单字段、汇总卡扩展、资产卡展示折旧三指标与保修 pill。 |
| `docs/v16/asset-insights.md` | 新增 | 本文档。 |

## 6. 验证结果（2026-12-20 实测）

| 命令（目录） | 结果 |
| --- | --- |
| `cd server && npx tsx scripts/check-asset-insights.mts` | `RESULT: 70 passed, 0 failed`（只使用临时目录 SQLite，不触碰真实 `data/lifeos.db`，不联网；覆盖：三方法手算/不变量/尾差、残值与非法输入边界、时区日界、保修 none/ok/upcoming/expired 与跨年闰年、旧库 DROP 列后迁移幂等、`PUT /api/assets` 新字段与枚举校验、`GET /api/asset-insights` 的 401/400/共享可见性/软删排除/汇总/提醒排序/`today` 切换）。 |
| `cd server && npx tsc -p tsconfig.json --noEmit` | 0 errors（`TOTAL_ERRORS=0`）。 |
| `cd app && flutter test --no-pub test/asset_insights_test.dart test/widget_test.dart` | `+44: All tests passed!`（新增 43 个纯逻辑测试 + 既有 `widget_test.dart` 1 个）。 |
| `cd app && flutter test --no-pub test/asset_insights_test.dart` | `+43: All tests passed!`。 |
| `cd app && flutter analyze --no-pub lib/pages/assets_depreciation_page.dart lib/services/app_state.dart lib/utils/asset_insights.dart test/asset_insights_test.dart` | 无 error / warning；仅 info 级：新页面 1 条 `deprecated_member_use`（`package:flutter/material.dart` 项目全局既有写法，非本增量引入）、`app_state.dart` 中 12 条既有 info（均不在本次修改行）。 |

### 未验证 / 未覆盖

- **真实设备 UI 渲染与交互**：没有起模拟器/真机做点按验收；新增下拉与保修输入框只经 `flutter analyze` 静态类型检查，未写 Widget 级交互测试。断言过的运行时行为仅限纯逻辑层（`asset_insights_test.dart`）与服务端脚本（含路由 HTTP 级测试）。
- **真实数据库迁移**：迁移只在脚本里用临时 SQLite 模拟旧表（删列后重跑 `migrateExtraColumns`）验证；未在真实 `data/lifeos.db` 上执行迁移。
- **端到端同步**：`addAsset` 新字段经 outbox 到服务端 `PUT /api/assets` 的链路未在真机/完整 App 同步流程中跑通；仅资源层写入与枚举校验由服务端脚本覆盖。
- **flutter analyze 全工程**：只分析了本次触及的 4 个 Dart 文件；全工程其它既有 info/warning 不在本次范围。
