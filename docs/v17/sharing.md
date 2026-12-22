# LifeOS v1.7 · 家庭共享分人展示：服务端契约（偏好 / 历史收回 / 账单只读共享）

> 对应方案：[LifeOS-家庭共享分人展示与新增功能整合实施总方案.md](../../../docs/03-历史/总方案与版本/LifeOS-家庭共享分人展示与新增功能整合实施总方案.md) §4.1、§4.2。
> 实现位置：`server/src/lib/sharing.ts`、`server/src/routes/sharing.ts`、`server/src/app.ts`（管理员账单）、
> `server/src/db/schema.sql`、`server/src/db/index.ts`、`server/src/lib/resources.ts`、`server/src/lib/sync.ts`、`server/src/lib/region.ts`。
> 回归测试：`server/test/sharing.test.ts`。本文档与实现逐字段一致；如后续调整接口，请同步修订本文件。

## 0. 总览

| # | 方法与路径 | 登录 | 说明 |
|---|-----------|------|------|
| 1 | `GET /api/sharing/preferences` | 任意成员 | 读取本人分享偏好（默认值 + 已存补丁深合并） |
| 2 | `PATCH /api/sharing/preferences` | 任意成员 | 局部更新偏好；`version+1`；`expected_version` 乐观锁；保留未知字段 |
| 3 | `POST /api/sharing/reclaim/preview` | 任意成员 | 历史分享按年预览（只读，不落库）——首批仅 `trips` |
| 4 | `POST /api/sharing/reclaim` | 任意成员 | 按年批量收回本人 `family` 行程；`operation_id` 幂等 |
| 5 | `PATCH /api/transactions/:id/sharing` | 仅交易 owner 本人 | 显式开启/关闭一笔账单的公共费用共享（`{ "shared": true \| false }`） |
| 6 | `PUT /api/transactions` / `POST /api/transactions/sync` | 仅交易 owner 本人 | 通用同步字段白名单新增 `is_shared`（布尔或 `0/1`），新建缺省私有 |
| 7 | `GET /api/admin/family-transactions` | 仅 admin | 家庭账单只读视图：只聚合**本人主动共享**的已确认交易，`rows` 不含 `note` |
| 8 | `GET /api/admin/family-transactions/preview` | 仅 admin | 改造前后差异（仅计数/汇总，无任何明细） |

通用约定：

- 认证：所有接口沿用现有 `X-API-Key` 请求头；缺失/无效 Key → `401`（`app.ts` onRequest 统一拦截，响应体为既有未登录错误结构）。
- 请求/响应均为 JSON（`content-type: application/json`）；非 JSON 对象请求体会被路由以 `400 validation_error` 拒绝（`PATCH /api/transactions/:id/sharing` 同）。
- 错误响应统一由 `HttpError(statusCode, code, message, extra?)` 经 `app.ts` 错误处理器输出：

  ```json
  { "error": "<code>", "message": "<中文说明>", "...": "可选附加字段（如 version / preferences / operation_id）" }
  ```

- 管理员判定沿用 `req.member.role === 'admin'`；非管理员访问 `/api/admin/*` → `403 { "error": "forbidden", "message": "..." }`。
- 所有时间戳为 ISO-8601 UTC（`nowIso()`，形如 `2026-12-20T13:00:00.000Z`）。

---

## 1. 数据模型与迁移

### 1.1 新表 `member_sharing_prefs`（成员分享偏好，独立于 `member_settings`）

```sql
CREATE TABLE IF NOT EXISTS member_sharing_prefs (
  member_id   TEXT PRIMARY KEY REFERENCES members(id),
  prefs_json  TEXT NOT NULL DEFAULT '{}',
  version     INTEGER NOT NULL DEFAULT 0,
  updated_at  TEXT
);
```

- **每个成员至多一行**；首次读取（GET）不会创建行——无行即 `version = 0`、`prefs_json = {}`（全部用默认值回退）。
- `prefs_json` **只保存补丁与未知字段**，不预写默认值：未修改的模块、未修改的开关都不落库。
- `version`：每次成功 `PATCH` 后 `+1`（空补丁 `{}` 也 `+1`）；用于 `expected_version` 乐观锁，也是 `POST /api/sharing/reclaim` 响应里 `version` 的来源。
- `updated_at`：最近一次成功 `PATCH` 的时间；GET 不写。
- **与通用 `member-settings` 资源完全隔离**：`member_settings` 表结构及 `/api/member-settings` 的通用 key/value 同步（`home_json` / `ai_caps_json` / `persona_json` 等）保持不变。旧客户端继续写 `home_json`（哪怕内含形似 `modules.trips.share_new` 的结构）不会读取、覆盖或推进本表；新偏好也不会回写到 `member_settings`。

### 1.2 新表 `sharing_operations`（历史收回幂等日志）

```sql
CREATE TABLE IF NOT EXISTS sharing_operations (
  operation_id  TEXT PRIMARY KEY,
  member_id     TEXT NOT NULL,
  resource      TEXT NOT NULL,
  request_json  TEXT NOT NULL,
  result_json   TEXT NOT NULL,
  created_at    TEXT NOT NULL
);
```

- `operation_id` 全局唯一（主键），是幂等键；`request_json` 为归一化后的请求指纹 `{"resource":"trips","years":[2024,2025]}`（`years` 已去重升序）；`result_json` 为首次成功结果（与当次 HTTP 响应体逐字段相同，含当时的 `version`）。

### 1.3 `transactions.is_shared`（账单显式共享标记）

```sql
is_shared INTEGER NOT NULL DEFAULT 0 CHECK (is_shared IN (0, 1))
```

- 新库：`schema.sql` 中 `transactions` 表直接包含该列（位于 `related_txn_no` 之后）。
- 旧库：启动时 `getDb()` 的幂等迁移 `migrateSharing(db)`（在 `migrateTransactions(db)` 之后执行）：
  - `PRAGMA table_info(transactions)` 无 `is_shared` → `ALTER TABLE transactions ADD COLUMN is_shared INTEGER NOT NULL DEFAULT 0 CHECK (is_shared IN (0, 1))`；**既有交易全部默认 `0`（私有）**，不会被追溯共享。
  - `CREATE TABLE IF NOT EXISTS member_sharing_prefs / sharing_operations`。
  - 更老的库若触发 `migrateTransactions` 的表重建路径，重建后的新表同样包含 `is_shared`（`pick('is_shared','0')`），随后 `migrateSharing` 补列/建表保持幂等；重复重启不报错、不改已有数据。
- 缺省 `0`；只有 `1` 才进入管理员家庭视图。

---

## 2. 成员分享偏好

### 2.1 模块与默认值（固定 16 个模块 × 3 个布尔开关）

模块键固定且顺序如下；每模块三个开关：`share_new`（新内容默认共享给家庭）、`show_on_home`（在家庭首页展示）、`notify`（变化通知）。

| # | 模块键 | 含义 | `share_new` | `show_on_home` | `notify` |
|---|--------|------|-------------|----------------|----------|
| 1 | `trips` | 旅行足迹 | `true` | `true` | `true` |
| 2 | `albums` | 家庭相册 | `true` | `true` | `true` |
| 3 | `anniversaries` | 纪念日 | `true` | `true` | `true` |
| 4 | `shopping` | 采购/购物清单 | `true` | `true` | `true` |
| 5 | `kitchen` | 厨房/菜谱 | `true` | `true` | `true` |
| 6 | `chores` | 家务 | `true` | `true` | `true` |
| 7 | `schedule` | 家庭日程 | `true` | `true` | `true` |
| 8 | `courses` | 课程表（默认共享忙闲） | `true` | `true` | `true` |
| 9 | `shifts` | 班次（默认共享忙闲） | `true` | `true` | `true` |
| 10 | `assets` | 资产 | `true` | `true` | `true` |
| 11 | `subscriptions` | 订阅 | `true` | `true` | `true` |
| 12 | `shared_expenses` | 共同支出 | `true` | `true` | `true` |
| 13 | `ledger` | 个人账本 | `false` | `false` | `false` |
| 14 | `grades` | 成绩 | `false` | `false` | `false` |
| 15 | `health` | 健康 | `false` | `false` | `false` |
| 16 | `ai` | AI 对话/记忆 | `false` | `false` | `false` |

- 默认值**只作为缺省回退**：`GET`/`PATCH` 返回的 `defaults` 永远是上表的纯默认值，不受任何已存补丁影响；`preferences` 才是「默认值 ← 已存补丁」深合并后的生效值。
- 对已知模块，已存对象里缺省的开关用默认值补齐（例：只存了 `trips.share_new=false`，则 `trips.show_on_home`、`trips.notify` 仍为 `true`）。

### 2.2 `GET /api/sharing/preferences`

- 登录成员（任意角色）读取**自己**的偏好；未登录 `401`。无参数。
- 响应 `200`，**顶层恰为 5 个字段**：

| 字段 | 类型 | 说明 |
|------|------|------|
| `member_id` | `string` | 当前登录成员 id |
| `version` | `integer ≥ 0` | 当前偏好版本；从未 PATCH 过为 `0` |
| `preferences` | `object` | 生效偏好：`{ modules: { ...16 个已知模块（各含三布尔开关）+ 已存未知模块/未知字段 }, ...已存未知顶层字段 }` |
| `defaults` | `object` | 纯默认值，恒为 `{ "modules": { ...16 个模块 × 三个默认布尔 } }` |
| `effective_scope` | `object` | `{ "kind": "family", "member_ids": string[] }`；`member_ids` = 当前家庭**未软删除**成员 id，按 `joined_at ASC, id ASC`（`members.deleted_at IS NULL`） |

示例（成员 `m_a`，已把 `trips.share_new` 改为 `false`，存了未知模块 `custom_widget`，从未 PATCH 过则 `version` 为 `0` 且 `preferences` 与 `defaults` 完全一致）：

```json
{
  "member_id": "m_a",
  "version": 1,
  "preferences": {
    "modules": {
      "trips": { "share_new": false, "show_on_home": true, "notify": true },
      "albums": { "share_new": true, "show_on_home": true, "notify": true },
      "anniversaries": { "share_new": true, "show_on_home": true, "notify": true },
      "shopping": { "share_new": true, "show_on_home": true, "notify": true },
      "kitchen": { "share_new": true, "show_on_home": true, "notify": true },
      "chores": { "share_new": true, "show_on_home": true, "notify": true },
      "schedule": { "share_new": true, "show_on_home": true, "notify": true },
      "courses": { "share_new": true, "show_on_home": true, "notify": true },
      "shifts": { "share_new": true, "show_on_home": true, "notify": true },
      "assets": { "share_new": true, "show_on_home": true, "notify": true },
      "subscriptions": { "share_new": true, "show_on_home": true, "notify": true },
      "shared_expenses": { "share_new": true, "show_on_home": true, "notify": true },
      "ledger": { "share_new": false, "show_on_home": false, "notify": false },
      "grades": { "share_new": false, "show_on_home": false, "notify": false },
      "health": { "share_new": false, "show_on_home": false, "notify": false },
      "ai": { "share_new": false, "show_on_home": false, "notify": false },
      "custom_widget": { "enabled": true, "note": "未知模块" }
    }
  },
  "defaults": {
    "modules": {
      "trips": { "share_new": true, "show_on_home": true, "notify": true },
      "albums": { "share_new": true, "show_on_home": true, "notify": true },
      "anniversaries": { "share_new": true, "show_on_home": true, "notify": true },
      "shopping": { "share_new": true, "show_on_home": true, "notify": true },
      "kitchen": { "share_new": true, "show_on_home": true, "notify": true },
      "chores": { "share_new": true, "show_on_home": true, "notify": true },
      "schedule": { "share_new": true, "show_on_home": true, "notify": true },
      "courses": { "share_new": true, "show_on_home": true, "notify": true },
      "shifts": { "share_new": true, "show_on_home": true, "notify": true },
      "assets": { "share_new": true, "show_on_home": true, "notify": true },
      "subscriptions": { "share_new": true, "show_on_home": true, "notify": true },
      "shared_expenses": { "share_new": true, "show_on_home": true, "notify": true },
      "ledger": { "share_new": false, "show_on_home": false, "notify": false },
      "grades": { "share_new": false, "show_on_home": false, "notify": false },
      "health": { "share_new": false, "show_on_home": false, "notify": false },
      "ai": { "share_new": false, "show_on_home": false, "notify": false }
    }
  },
  "effective_scope": { "kind": "family", "member_ids": ["m_admin", "m_a", "m_b"] }
}
```

> 注：`preferences.modules` 会包含存储中出现过的未知模块/未知字段；`defaults.modules` 永远只有上表 16 个模块。若存有未知顶层字段，它们会原样出现在 `preferences` 顶层。

### 2.3 `PATCH /api/sharing/preferences`

- 登录成员修改**自己**的偏好；未登录 `401`。请求体：

```json
{
  "patch": { "modules": { "trips": { "share_new": false } } },
  "expected_version": 3
}
```

| 字段 | 必需 | 规则 |
|------|------|------|
| `patch` | 必需 | 必须是 JSON 对象（`{}` 为空补丁：内容不变但 `version` 仍 `+1`）；非对象 → `400 validation_error` |
| `patch.modules` | 可省略 | 若出现（且非 `undefined`）必须是对象；数组/`null`/标量 → `400 validation_error` |
| `patch.modules.<已知模块>` | 可省略 | 若出现必须是对象；其中 `share_new` / `show_on_home` / `notify` **若出现必须是布尔**（`'yes'`/`1`/`0`/`null`/数组等一律 `400 validation_error`） |
| `patch.modules.<未知模块>` | 可省略 | 不校验类型、不解释内容，原样深合并保存（可为对象/数组/任意标量） |
| `patch.modules.<已知模块>.<未知字段>` | 可省略 | 原样保留（不校验类型） |
| `patch.<未知顶层字段>` | 可省略 | 原样保留 |
| `expected_version` | 可省略 | 若出现必须是非负整数（`number` 且 `Number.isInteger` 且 `≥ 0`）；`'1'`、`1.5`、`-1`、`null` → `400 validation_error`；省略或 `undefined` 表示不做版本检查 |

处理语义（单事务 `db.transaction`）：

1. 读取当前行（无行 = `version 0`、`{}`）。
2. `expected_version` 存在且 `≠` 当前 `version` → **`409 version_conflict`**，不写任何数据，响应附带当前 `version` 与 `preferences`（完整同 GET 结构）：

   ```json
   {
     "error": "version_conflict",
     "message": "分享偏好版本冲突：期望 0，当前 1",
     "version": 1,
     "preferences": { "modules": { "trips": { "share_new": false, "show_on_home": true, "notify": true }, "albums": { "share_new": true, "show_on_home": true, "notify": true }, "...": "其余模块同 GET" } }
   }
   ```

3. 否则对已存 `prefs_json` 做**深合并**（普通对象递归合并、patch 键覆盖；数组/标量整体替换；`null` 为显式置空）：`merged = deepMerge(stored, patch)`。旧字段、未知字段、未知模块不丢。
4. `version = 当前 version + 1`，`updated_at = nowIso()`，`UPSERT member_sharing_prefs`。
5. 返回 `200`，响应体与 `GET /api/sharing/preferences` **同形**（`member_id / version / preferences / defaults / effective_scope` 五字段），`version` 为新版本。

补充：

- 各成员偏好完全独立；甲的 `PATCH` 不影响乙的 `version` 与内容。
- 存储只保留「默认值的差异 + 未知字段」：上例第一次 PATCH 后 `prefs_json` 恰为 `{"modules":{"trips":{"share_new":false}}}`（不会出现 `albums` 等未修改模块，也不会把 `trips` 的另两个开关展开写死）。
- 已知模块的未知字段也可通过 `PATCH` 写入并原样保留，例如 `{"patch":{"modules":{"trips":{"notify":false,"extra_flag":"keep-me","nested":{"x":1}}}}}` 后，`preferences.modules.trips` 含 `extra_flag` 与 `nested`，再次 `PATCH` 其他开关不会丢失它们；后续对 `nested` 的局部 `PATCH` 会继续深合并。
- 校验先于版本检查：请求体结构/类型不合法一律 `400 validation_error`（先校验 `expected_version` 与 `patch`），不与 `409` 混淆。

---

## 3. 历史分享按年预览与批量收回（首批仅 `trips`）

### 3.1 数据来源（表与列，均以 `schema.sql` 实际结构核对）

| 来源 | 使用的列 | 说明 |
|------|----------|------|
| `trips` | `id`、`owner_id`、`visibility`、`deleted_at`、`start_date`、`end_date`、`city_name`、`province`、`country`、`notes`、`photo_urls_json`、`rev`、`updated_at`、`change_seq` | 行程没有 `title` 列：标题从 `notes` 首行元信息 `〔LifeOS足迹〕{"title":"..."}` 解码（与 app `decodeTripNotes` 同前缀）；无元信息/损坏/空标题时依次回退 `city_name` → `province` → `"未命名行程"`（`trim` 后） |
| `trip_memories` | `trip_id`、`deleted_at` | 回忆计数只看 `deleted_at IS NULL` 的行；`owner_id`/`image_url` 不参与统计（不做成员/图片过滤） |
| `trip_participants` | — | 收回不改动同行记录（`trip_id/member_id/status/...` 原样保留；对方仅因行程变为 `visibility='self'` 而不可见） |
| `family_photos` | — | **不参与**统计：旅行照片口径为 `trips.photo_urls_json`（与 app `tripPhotoUrls` 一致），不读取 `family_photos` 表（行程年份与相册照片无可靠绑定） |
| `perm_versions` | 经 `bumpPermVersions(db, 'trips')` | 全员（含操作者）`trips` 权限版本 `+1`，`updated_at` 刷新；与行程更新同一事务 |
| `sharing_operations` | 全部列 | 幂等日志 |

**年份字段（口径）**：`trips.start_date` 的年份（`'YYYY-MM-DD'` 形如字符串的前 4 位数字，按本地日期直取年份，不做时区换算）。`start_date` 无法解析出年份时回退 `trips.end_date`；两者皆无 → 年份记 `0`（永不命中 `2000..2100`）。`years` 需显式给出；不提供“全量/自动扫描历史年份”的隐式模式。

**城市口径（与 app 旅行地图统计一致）**：

- 城市取 `trips.city_name`（`trim`）；为空 → 该行程不计入任何城市（仍计入 `eligible_count/photo_count/memory_count`）。
- 城市名归一 `cityStem`：长度 ≤ 2 原样；否则剥一次尾部行政后缀 `特别行政区|自治州|自治县|地区|林区|市|区|县|镇`（如 `成都市` → `成都`，`湘西土家族苗族自治州` 仅剥 `自治州`）。
- 省份短名 `tripProvinceShort(province, city_name)`：
  1. `province` 能归一为省级（`四川省` → `四川`、`重庆市`/`重庆` → `重庆`、自治区/特别行政区等）→ 用之；
  2. 否则由 `city_name` 按全国地级市/区县索引推断（跨省同名不猜，返回空）；
  3. 否则由 `province` 文本兜底推断；
  4. 仍无法识别 → 原样 `trim` 的 `province` 文本（可为 `""`）。
- 同一城市键 `key = "<省份短名>|<keyCity>"`，`keyCity = 省份短名非空 ? cityStem(city_name) : 原始 city_name`（省份无法识别时退回完整原始城市名，避免把不同省同名城市错误合并）。
- 输出 `city` = `keyCity`（一般即 `cityStem`，如 `成都`），`province` = 省份短名（如 `四川`；跨省直辖市为 `重庆`；无法识别时可为 `""`）。

### 3.2 `POST /api/sharing/reclaim/preview`

- 登录成员（任意角色）；只统计**当前登录成员本人**的数据。未登录 `401`。
- 请求体：

```json
{ "resource": "trips", "years": [2024, 2025] }
```

| 字段 | 规则 | 错误 |
|------|------|------|
| `resource` | 目前仅 `'trips'` | 其他值/缺省/`null` → `400 { "error": "unsupported_resource", "message": "暂仅支持按年收回历史分享的 trips（旅行行程）" }`（先于 `years` 校验） |
| `years` | 非空数组；每项必须是 `2000..2100` 的整数（`number`，拒绝字符串/小数/`null`/越界）；归一化：去重并升序，响应中的 `years` 为归一结果 | 非法 → `400 { "error": "validation_error", "message": "..." }` |

- **统计范围（eligible，预览与执行共用同一套计算）**：
  `trips.owner_id = 当前成员` **且** `trips.visibility = 'family'` **且** `trips.deleted_at IS NULL` **且** `年份(start_date, 回退 end_date) ∈ years`。
  不计入：他人行程、`owner_id IS NULL` 的 legacy 家庭历史、已 `self`、已删除、年份不在 `years` 的行程（即使仍是 `family`）。
- **`photo_count`**：eligible 行程的 `photo_urls_json` 中有效照片 URL 条数之和。解析：JSON 字符串数组；非字符串项忽略；逐项 `trim`；空串忽略；**去重保序**（同一行程内重复 URL 只计一次）；字段缺省/非字符串/损坏 JSON/非数组 → `[]`。
- **`memory_count`**：`trip_memories` 中 `trip_id ∈ eligible` 且 `deleted_at IS NULL` 的条数（任何成员写的回忆都计入，同一条回忆只属于一个行程，不会跨行程重复计）。
- **`affected_cities`（「可能减少的点亮城市」）**：某个城市键**仅凭本次 eligible 行程才被点亮**才计入，即：该键出现在 eligible 行程中，且**不存在任何保留行程覆盖同一键**。
  - 保留行程 = 当前成员**其余未删除行程**（`owner_id = 当前成员 AND deleted_at IS NULL`，任意 `visibility`，含 `self`；且不满足 eligible 的，例如范围外年份的 `family` 行程）。
  - 注意 1：范围外年份（如只选 `[2024]` 时保留的 2025 年 `family` 成都行程）也属于保留行程 → 成都若仍有它覆盖，则不计入 `affected_cities`；即使它的 `visibility` 也是 `family`、收回后仍留在家庭视图。
  - 注意 2：他人（含 admin）的行程、legacy（`owner_id IS NULL`）行程、已删除行程**不**为当前成员保留城市。故 `affected_cities` 只看当前成员自己的未删行程。
  - 计算方式：`aff = { key ∈ eligible 覆盖的键 | key ∉ retained }`；`affected_cities` 列出 `aff` 中的键，`trip_count` = 本次 eligible 中覆盖该键的行程条数；`by_year[i].affected_cities` 用同一 `aff` 规则（若某键仅因保留行程被排除，则在总览与所有年份分桶里都不出现），`trip_count` = 该年份 eligible 中覆盖该键的条数。
  - 排序：`trip_count` 降序 → `city` 升序（中文按 `zh-Hans-CN` 拼音 `localeCompare`）→ `province` 升序。
- **`by_year`**：对归一后的 `years` 逐项输出（升序），每项 `{ year, eligible_count, photo_count, memory_count, affected_cities }`，各项之和等于总览（`affected_cities` 除外，见上：按年份桶内的 `trip_count` 计数，且只含 `aff` 中的键）。
- **`can_reclaim`**：`eligible_count > 0`。
- 预览严格只读：不创建 `sharing_operations`、不写 `member_sharing_prefs`、不改 `trips`、不 bump `perm_versions`。

响应 `200`：

```json
{
  "resource": "trips",
  "years": [2024, 2025],
  "eligible_count": 3,
  "photo_count": 4,
  "memory_count": 1,
  "affected_cities": [
    { "city": "成都", "province": "四川", "trip_count": 2 },
    { "city": "重庆", "province": "重庆", "trip_count": 1 }
  ],
  "by_year": [
    {
      "year": 2024,
      "eligible_count": 2,
      "photo_count": 3,
      "memory_count": 1,
      "affected_cities": [
        { "city": "成都", "province": "四川", "trip_count": 1 },
        { "city": "重庆", "province": "重庆", "trip_count": 1 }
      ]
    },
    {
      "year": 2025,
      "eligible_count": 1,
      "photo_count": 1,
      "memory_count": 0,
      "affected_cities": [
        { "city": "成都", "province": "四川", "trip_count": 1 }
      ]
    }
  ],
  "can_reclaim": true
}
```

> 顶层字段固定：`resource, years, eligible_count, photo_count, memory_count, affected_cities, by_year, can_reclaim`。
> 命中为空时：`can_reclaim=false`，各计数 `0`，`affected_cities=[]`，`by_year` 仍逐年份给出全 `0` 项。

### 3.3 `POST /api/sharing/reclaim`

- 登录成员；未登录 `401`。请求体：

```json
{ "resource": "trips", "years": [2024, 2025], "confirm": true, "operation_id": "reclaim-trips-20241220-0001" }
```

| 字段 | 规则 | 错误 |
|------|------|------|
| `resource` | 仅 `'trips'` | `400 unsupported_resource`（先于其他字段校验） |
| `years` | 同 §3.2（非空整数数组 `2000..2100`；去重升序后作为归一化 `years`） | `400 validation_error` |
| `confirm` | 必须**严格等于** `true`（`false`/`'true'`/`1`/缺省/`null` 均拒绝） | `400 validation_error` |
| `operation_id` | 必须是 `string`；`trim()` 后非空且长度 `≤ 128`（前后空白被去除，trim 后的值即幂等键与响应中的 `operation_id`）；非字符串/`null`/空串/纯空白/超长 → 拒绝 | `400 validation_error` |

校验顺序：`resource → years → confirm → operation_id`；任一失败即 `400`，不落库、不改行程、不 bump。

**执行语义（全部在同一个 `db.transaction` 内）**：

1. 以 `operation_id` 查 `sharing_operations`：
   - **不存在** → 继续执行；
   - 已存在且 `member_id` 相同、`resource` 相同、`request_json` 相同（即归一后的 `{resource, years}` 完全一致，`years` 顺序/重复不影响判定）→ **直接返回首次保存的 `result_json`**（HTTP `200`，响应体逐字节同首次；不改任何表、不再 bump）；
   - 已存在但成员不同、资源不同或 `years`（归一后）不同 → **`409 operation_conflict`**，不执行任何部分操作、不写日志、不 bump：

     ```json
     { "error": "operation_conflict", "message": "operation_id 已被其他成员或其他请求使用", "operation_id": "reclaim-trips-20241220-0001" }
     ```

2. 重新计算 eligible（同一套 §3.2 口径；按 `start_date ASC, id ASC` 顺序）。
3. 逐条执行 `UPDATE trips SET visibility='self', rev = rev + 1, updated_at = ? WHERE id = ? AND owner_id = ? AND visibility = 'family' AND deleted_at IS NULL`；`change_seq` 由既有 `AFTER UPDATE` 触发器自增（与 `sync.ts` 的同步游标机制一致）；`updated_at` 为本次操作统一的时间戳。
   - 绝不改动：他人的行程、`owner_id IS NULL` 的 legacy 家庭历史、已 `self` 的行程、已删除行程、年份未命中的行程（`reclaimed_count` 之外的任何行逐字段不变）。
   - 每条命中行记录 `{ trip_id, title, year, status: "reclaimed", reason: null }`（`title` 口径见 §3.1，`year` 即用于命中的年份）。
   - 极端并发/竞态下若某行 UPDATE 的 `changes = 0`，该条记为 `{ ..., status: "skipped", reason: "not_eligible" }` 并计入 `skipped_count`（正常单进程事务下不会出现）。
4. 仅当 `reclaimed_count > 0` 时调用 `bumpPermVersions(db, 'trips')`（不传 `memberIds` → 全体成员含操作者）与行程更新同一事务提交：`perm_versions.trips` 全员 `+1`、`updated_at.trips` 刷新、`sync_counter` 前进。若无任何行程被收回（空命中、或同范围换新 `operation_id` 的重复收回），**不 bump**、不改 `trips`，但同样记录一条 `reclaimed_count: 0` 的操作日志并返回 `200`。
5. `version` = 操作完成后当前成员的 `member_sharing_prefs.version`（**分享偏好版本，不是权限版本**；收回本身不改偏好，无偏好行时为 `0`）。
6. 将结果写入 `sharing_operations` 并提交；返回 `200`。

响应体字段（顶层恰为 7 个）：

| 字段 | 类型 | 说明 |
|------|------|------|
| `operation_id` | `string` | trim 后的幂等键 |
| `resource` | `"trips"` | — |
| `years` | `number[]` | 去重升序后的年份 |
| `version` | `integer` | 操作后当前成员的分享偏好 `version`（未改过偏好 = `0`；PATCH 成功每次 +1，收回不改变它） |
| `reclaimed_count` | `integer` | 实际被置为 `self` 的行程数（`status="reclaimed"` 条数） |
| `skipped_count` | `integer` | `status="skipped"` 条数（正常为 `0`） |
| `results` | `array` | 每条命中行程一项：`{ "trip_id": string, "title": string, "year": integer, "status": "reclaimed" \| "skipped", "reason": null \| "not_eligible" }`，按 `start_date ASC, id ASC` |

```json
{
  "operation_id": "reclaim-trips-20241220-0001",
  "resource": "trips",
  "years": [2024, 2025],
  "version": 3,
  "reclaimed_count": 3,
  "skipped_count": 0,
  "results": [
    { "trip_id": "t1", "title": "成都春游", "year": 2024, "status": "reclaimed", "reason": null },
    { "trip_id": "t2", "title": "重庆", "year": 2024, "status": "reclaimed", "reason": null },
    { "trip_id": "t3", "title": "成都", "year": 2025, "status": "reclaimed", "reason": null }
  ]
}
```

**幂等与冲突小结**

| 情形 | 结果 |
|------|------|
| `operation_id` 首次出现 | 正常执行并保存结果；`reclaimed_count > 0` 时全员 `perm_versions.trips +1` |
| 同成员 + 同 `resource` + 同归一化 `years`（含年份顺序/重复不同、`operation_id` 前后空白不同） | `200`，逐字段返回首次结果（含首次的 `version` 与 `results`）；不重复执行、不再 bump、不改 `updated_at/change_seq/rev`、不新增日志 |
| 同 `operation_id`，同成员但 `years`（归一后）不同 / `resource` 不同；或不同成员复用 | `409 { "error": "operation_conflict", "message": "...", "operation_id": "..." }`；无任何写入、无 bump |
| 新 `operation_id` 但范围内已无 eligible | `200`，`reclaimed_count=0, skipped_count=0, results=[]`；不 bump、不改行程；记录一条日志 |
| 再次预览同一年份 | `eligible_count=0, can_reclaim=false`（原 `family` 行程已变 `self`） |

**收回后的可见性与协同影响**

- 被收回行程 `visibility` 变为 `self`：其他成员（含 admin）的 `GET /api/trips`、`GET /api/trips/:id`（`404`）、`GET /api/trips?after_seq=…` 增量拉取均不再返回；同步游标与既有可见性过滤（`tripVisibilityWhere` / `participants` 等）自动生效，无需额外清理。
- 行程作者本人仍可见、可继续编辑自己的已收回行程（`owner_id` 不变，`GET /api/trips` 含 `self` 行程）。
- `trip_participants` 同行确认记录与 `trip_memories` 回忆**保留不删**（仅行程不可见；同行者不能通过重写同行/回忆把行程“恢复”为可见——写权限仍按行程可见性校验）。
- `/api/perm-versions`：收回触及至少一条行程时，全体成员（含操作者）的 `versions.trips` 均 `+1`，客户端据此触发重新拉取。

---

## 4. 管理员家庭账单：只读、仅「本人主动共享」的公共费用

改造前：`GET /api/admin/family-transactions` 把全体成员**全部**已确认私人交易汇总并列出近 100 条明细（含 `note`），管理员可读全家私人账本。
改造后：只有**交易所有者本人显式共享**（`is_shared = 1`）的交易进入管理员家庭视图；默认新建交易私有（`0`）。

### 4.1 共享开关（仅 owner 本人可改）

**方式 A（专用接口）**：`PATCH /api/transactions/:id/sharing`

- 请求体：`{ "shared": true }` 或 `{ "shared": false }`；`shared` **必须是布尔值**（`'true'`/`1`/`null`/缺省 → `400 validation_error`）；非对象请求体同样 `400 validation_error`。未登录 `401`。
- 授权与错误：
  - 记录不存在或 `deleted_at IS NOT NULL` → `404 { "error": "not_found", "message": "交易不存在或无权访问" }`；
  - 记录存在但 `owner_id ≠ 当前成员` → **`403 { "error": "forbidden", "message": "仅交易记录所有者本人可切换共享状态" }`**（管理员也不能代改他人交易）；
  - 仅 `owner_id = 当前成员` 且未删的交易可切换。
- 成功 `200`：`{ "id": "txn_1", "is_shared": 1, "shared": true, "updated_at": "2026-12-20T13:00:00.000Z" }`（`is_shared` 为 `0|1`，`shared` 为布尔回显；更新 `updated_at`，`change_seq` 由触发器自增）。关闭共享返回 `is_shared: 0, shared: false`。

**方式 B（通用资源字段）**：`PUT /api/transactions`、`POST /api/transactions/sync` 的字段白名单新增 `is_shared`。

- 可接受值：布尔 `true/false` 或数字 `0/1`（入库统一为 `1/0`）；其他类型（`'yes'`、`2`、`-1`、`null`、对象、数组）→ `400 { "error": "invalid", "message": "is_shared 仅支持布尔值或 0/1" }`（`sync.ts` 的既有校验错误码 `invalid`）。
- 新建时不带 `is_shared` → 默认 `0`（私有）；更新时只在请求体出现 `is_shared` 才改变其值。
- 仍受既有私有资源权限约束：只能写自己的交易；他人不能通过 `PUT`/`sync` 修改别人交易的 `is_shared`（既有行级权限 `403/404`）。

> 两种方式等价、可混用；app 端推荐方式 A。共享是**显式、可随时撤销**的：关闭后该交易立即从家庭账单消失。

### 4.2 `GET /api/admin/family-transactions`（仅 admin）

- 非 admin（含普通成员、无 Key）→ `403 { "error": "forbidden", "message": "仅管理员可查看家庭共享账单" }` / `401`。
- 聚合范围：`transactions.deleted_at IS NULL AND confirm_status = 'confirmed' AND is_shared = 1`。待确认（pending）、已软删、未共享的交易一律不计。
- 响应 `200`，顶层恰为 6 个字段：

| 字段 | 类型 | 说明 |
|------|------|------|
| `total_expense` | `number` | 共享交易中 `type='expense'` 的金额合计（四舍五入到分，`Math.round((v+EPSILON)*100)/100`） |
| `total_income` | `number` | 共享交易中 `type='income'` 的金额合计（同上） |
| `by_member` | `array` | 每个**未软删除成员**一行 `{ member_id, member_name, expense, income, count }`，按 `joined_at ASC, id ASC`；**只统计其共享交易**，无共享交易或只有私有/待确认/已删交易的成员三项均为 `0` |
| `rows` | `array` | 最近 100 条共享已确认未删交易，按 `occurred_at DESC, id DESC LIMIT 100`；每行**只有** `id, owner_id, owner_name, amount, type, category, occurred_at`——**不包含 `note`**，也不含 `split_json / source / confirm_status / is_shared / created_at / updated_at / deleted_at / change_seq / trip_id / dedup_hash / kind / counterparty / related_txn_no` 等任何其他列 |
| `shared_only` | `true` | 固定标记：本视图恒为只读共享口径 |
| `excluded_private_count` | `integer` | `deleted_at IS NULL AND confirm_status = 'confirmed' AND is_shared = 0` 的交易**条数**（未被共享的已确认交易；仅数量，不泄露任何明细、金额或归属） |

```json
{
  "total_expense": 90,
  "total_income": 200,
  "by_member": [
    { "member_id": "m_admin", "member_name": "管理员", "expense": 0, "income": 0, "count": 0 },
    { "member_id": "m_a", "member_name": "甲", "expense": 50, "income": 200, "count": 2 },
    { "member_id": "m_b", "member_name": "乙", "expense": 40, "income": 0, "count": 1 }
  ],
  "rows": [
    { "id": "b-shared", "owner_id": "m_b", "owner_name": "乙", "amount": 40, "type": "expense", "category": "购物", "occurred_at": "2026-12-05T10:00:00.000Z" },
    { "id": "a-shared", "owner_id": "m_a", "owner_name": "甲", "amount": 50, "type": "expense", "category": "交通", "occurred_at": "2026-12-03T10:00:00.000Z" },
    { "id": "a-inc-shared", "owner_id": "m_a", "owner_name": "甲", "amount": 200, "type": "income", "category": "奖金", "occurred_at": "2026-12-02T10:00:00.000Z" }
  ],
  "shared_only": true,
  "excluded_private_count": 2
}
```

隐私边界：

- `rows` 只含上列 7 个字段，付款凭证、`note`、私人分类备注、附件/图片、拆分信息、对方账户等一律不出现在响应中（即使该交易已共享，`note` 也不带出）。
- 私有（`is_shared = 0`）交易只以数量形式体现在 `excluded_private_count`，不出现在 `rows / by_member / total_*` 的任何金额或计数里；`by_member` 不披露某成员有多少私有交易。
- 非 admin 无法访问（`403`）；管理员只读，不能借此接口修改任何人的交易或共享状态。

### 4.3 `GET /api/admin/family-transactions/preview`（仅 admin）

- 非 admin → `403 { "error": "forbidden", "message": "仅管理员可预览家庭共享账单" }`；未登录 `401`。
- 只返回三组汇总数字，**不含任何明细**（无 `rows`、无 `by_member`、无成员 id/姓名、无交易 id/备注/分类）：

| 字段 | 说明 |
|------|------|
| `legacy` | 改造前口径：全部未删且 `confirm_status='confirmed'` 交易（不分共享与否）的 `{ count, total_expense, total_income }` |
| `shared_only` | 改造后口径：上述交易中 `is_shared = 1` 的 `{ count, total_expense, total_income }` |
| `difference` | `legacy − shared_only` 的 `{ count, total_expense, total_income }`（即被移出管理员视图的私有部分汇总；金额同样四舍五入到分） |

```json
{
  "legacy": { "count": 5, "total_expense": 260, "total_income": 200 },
  "shared_only": { "count": 3, "total_expense": 90, "total_income": 200 },
  "difference": { "count": 2, "total_expense": 170, "total_income": 0 }
}
```

改造前后对照：

| 维度 | 改造前（legacy） | 改造后（shared_only） |
|------|------------------|------------------------|
| 纳入范围 | 所有成员、所有未删已确认交易 | 仅 `is_shared = 1` 且未删已确认交易 |
| 管理员可见明细 | 近 100 条，含 `note` 等全部列 | 近 100 条，仅 7 列，无 `note` |
| `by_member` | 统计全部已确认交易 | 仅统计共享交易（无共享成员全 0） |
| 私有交易 | 金额与明细均暴露给管理员 | 只贡献 `excluded_private_count` 一个数量，不泄露明细 |
| 默认新交易 | 自动进入 | 默认私有（`is_shared = 0`），需本人显式共享 |

---

## 5. 测试与验证

回归测试文件：`server/test/sharing.test.ts`（`node:test` + `tsx`；每个用例独立临时目录/空白 SQLite/临时 admin，不触碰真实库、不联网）。命令与真实结果：

```powershell
cd "D:\AI AL\lifeos\server"
npx tsc --noEmit                               # 退出码 0，无类型错误
npx tsx --test test/sharing.test.ts            # tests 8 / pass 8 / fail 0（约 1.9s）
npx tsx --test test/*.test.ts                  # 全量 tests 55 / pass 55 / fail 0（约 3.0s）
npx tsx scripts/verify.ts                      # 106 项：105 通过 / 1 失败（见下）
```

`server/test/sharing.test.ts` 的 8 个用例覆盖：

1. 偏好默认值（16 模块 × 3 开关）、GET 五字段形状、未登录 401、`effective_scope.member_ids` 按 `joined_at` 升序且排除软删成员、GET 不写库。
2. 局部 `PATCH` 深合并、`version+1`、空补丁、未知模块/未知顶层字段/已知模块未知字段保留、存储仅含补丁不写默认值、成员间隔离。
3. `expected_version` 冲突 `409 version_conflict`（附当前 `version` 与 `preferences`）、非法类型 `400 validation_error`、旧客户端写 `member-settings`（`home_json`/`ai_caps_json`/`persona_json`）不冲掉新偏好、之后仍可基于新版本继续 PATCH。
4. 预览计数（照片去重/忽略空白与非字符串、回忆（含他人写、排除已删）、城市归一与保留行程排除、`by_year`、仅本人、他人/legacy 不计）、参数校验（`validation_error` / `unsupported_resource`）、预览只读不 bump。
5. 收回只改本人 `family` 命中行程（`rev+1`、`updated_at`、`change_seq`），不动他人 / legacy(`owner_id IS NULL`) / `self` / 已删 / 范围外；同行确认与回忆保留；乙的列表、单条、`after_seq` 增量拉取不可见；乙不能借写回忆/同行“恢复”；甲仍可见可编辑；全员（含 admin 与操作者甲）`perm_versions.trips +1`。
6. `operation_id` 幂等（同请求及归一化等价请求原样返回首次结果、`sync_counter` 不变、无写入）、不同年份/不同成员复用 `409 operation_conflict` 且无部分执行、新 `operation_id` 空命中不 bump、参数校验（缺/假 `confirm`、缺/空/超长/非字符串 `operation_id`、`years` 非法、非 trips）、`operation_id` 恰 128 字符与前后空白 trim。
7. 管理员账单：新交易默认 `is_shared=0` 不出现、`PUT is_shared=true/1` 与 `PATCH /sharing` 共享后出现且 `rows` 无 `note`、私有/待确认/已删不计、`by_member` 仅共享交易且无共享成员全 0、`excluded_private_count`、非 admin 403、预览差值、共享开关仅 owner 可改（他人 403、管理员亦 403、不存在/已删 404、非法入参 400）、关闭共享后恢复私有、响应无任何私有交易 id/备注/分类泄露。
8. 旧库迁移：`transactions` 缺 `is_shared` 走 `ALTER TABLE` 补列（既有数据保留、默认 0、CHECK 生效、触发器恢复）；更老库缺 v1.6 列走重建路径后 `is_shared` 存在且默认 0；重复重启幂等。

`server/scripts/verify.ts` 的既有账单断言已同步改造（第 4 节）：原「管理员开启整合后可汇总全家账单」改为三步——默认私有新交易不出现在管理员家庭账单、本人 `PATCH /api/transactions/:id/sharing` 显式共享成功、管理员只读共享账单汇总且 `rows` 不含 `note`。实测三项均 PASS。该脚本 106 项中唯一失败为既有的图片读取项（`POST /api/uploads` 201 → `GET` 404），与本次分享/账单改动无关，未在本任务范围内处理。

---

## 6. 实现说明与契约对照（差异/补充）

| 项 | 说明 |
|----|------|
| `version` 在 `POST /api/sharing/reclaim` 中的含义 | = 操作后当前成员的**分享偏好版本**（`member_sharing_prefs.version`；未改过偏好为 `0`，收回不改变它；只有 `PATCH /api/sharing/preferences` 成功才 `+1`）。契约允许「或明确文档化含义」，本文档即该定义。 |
| `409 version_conflict` / `operation_conflict` 的附带字段 | 经 `HttpError(statusCode, code, message, extra)` 的 `extra` 透传到错误响应顶层：`version_conflict` 附 `version` 与 `preferences`；`operation_conflict` 附 `operation_id`。仍保留 `error`、`message`，与 app 端错误处理兼容。 |
| `skipped_count` / `status:"skipped"` | 契约要求响应带这两个字段；正常单进程事务下不会产生 skipped（全部命中均可更新）。实现为并发竞态下的防御（某条 UPDATE `changes=0` 记 `skipped` + `reason:"not_eligible"`），保证 `results.length = reclaimed_count + skipped_count`。 |
| `reclaim` 何时 bump `perm_versions` | 仅当本次确有行程被收回（`reclaimed_count > 0`）才 `bumpPermVersions(db,'trips')`（与更新同一事务、全员含操作者 `+1`）；空命中或同 `operation_id` 重放不 bump。 |
| 重复 `operation_id` 的“同请求”判定 | 以归一化后的 `{resource, years}` 为请求指纹（`years` 去重升序）；首次结果原样返回，其中 `years` 与 `version`、`results` 均为首次保存值。 |
| 未知字段/未知模块/空补丁 | 未知模块与未知字段（含已知模块内未知字段）不校验类型、深合并原样保存；`patch: {}` 合法且 `version+1`；`patch.modules` 若给出但为 `null`/数组/标量 → `400 validation_error`。 |
| `expected_version` 合法性 | 非负整数；`null` 视作非法（不是“省略”），省略请直接不传该键或传 `undefined`。 |
| `operation_id` | 非字符串（包括数字）→ `400 validation_error`；`trim` 后非空且 `≤128`；幂等键用 `trim` 后的值。 |
| 年份数据源 | 仅 `trips.start_date`（回退 `trips.end_date`）的年份；`trip_memories` 的 `created_at` 等不参与年份判断。 |
| 标题来源 | `trips` 无 `title` 列：`notes` 的 `〔LifeOS足迹〕{"title":…}` 元信息 → `city_name` → `province` → `"未命名行程"`。 |
| 照片来源 | `trips.photo_urls_json`（JSON 字符串数组、trim、非字符串忽略、空串忽略、去重保序）；**不读取** `family_photos`。 |
| 城市来源 | 仅 `trips.city_name` / `trips.province`（`cityStem` 归一 + 省级短名；跨省同名不猜；无法识别省份时以原始城市名做键）；`country/lat/lng` 不参与。 |
| `family-transactions` 排序 | `occurred_at DESC, id DESC LIMIT 100`（同一时刻按 id 降序稳定）。`by_member` 按 `joined_at ASC, id ASC`。 |
| `family-transactions` 新错误码 | 请求体/字段校验沿用各层既有错误码：专用 `PATCH /sharing` 与 sharing 路由为 `validation_error`；通用 `PUT`/`sync` 的 `is_shared` 类型错误为 `invalid`（既有校验错误码）；admin 非管理员为 `forbidden`；交易不存在/已删为 `not_found`。 |
| 软删成员的偏好 | 成员被软删除后不再出现在任何人的 `effective_scope.member_ids`；其历史偏好行保留（不主动清理）；其共享交易因 `by_member` 只列未删成员而不出现在成员行，但交易若仍满足 `is_shared=1 AND deleted_at IS NULL AND confirmed`，仍计入 `total_*` 与 `rows`（`rows.owner_name` 取 `members` 表原姓名）。 |
| 未触及范围 | 未改 `member_settings` 结构与 `/api/member-settings` 同步；未改 `/api/trips`、`/api/sync` 的可见性/同步逻辑（复用既有）；未改 app 端；未构建安装包。 |

## 7. 遗留项 / 后续可扩展

- 历史分享按年收回目前仅支持 `trips`；`albums / ledger / grades / health / ai` 等资源的同类收回待后续版本按相同模式扩展（`resource` 白名单 + 各自 eligible 口径）。
- 偏好开关的「生效」由各业务模块读取 `preferences.modules.<module>` 执行；本次服务端只提供持久化、版本与默认值，不改变既有资源级可见性规则（除 trips 收回与账单共享外）。
- `family_photos` 与行程无直接列关联，照片计数未纳入；如后续为相册建立 `trip_id` 绑定可扩展 `photo_count` 口径。
