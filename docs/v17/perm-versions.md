# v1.7 权限版本号（resource_perm_versions）—— 服务端 MVP

> 对应方案 §4.3 第 1 条「每成员、每资源的权限版本号」。本轮只交付**服务端**最小闭环（先跑通 `trips`），App 接入由后续任务完成。
> 服务端实现：`server/src/lib/perm-versions.ts`（规则/事务 helper）、`server/src/routes/perm-versions.ts`（只读接口）、`server/src/db/schema.sql`（建表）、`server/src/lib/sync.ts`（写路径同事务 bump）、`server/src/app.ts`（注册路由）。

## 1. 背景

P0 已保证「服务端按成员可见性过滤行程 / 媒体 / AI 上下文」，但家人旧手机上的本地缓存、派生摘要（城市统计、周报素材等）不会因为某条行程后来被设为 `self`、改归属或被软删而自动清掉。权限版本号是一个便宜的「缓存失效信号」：

- 服务端为每个成员 × 每个资源维护一个单调递增的整数 `version`；
- 只要某次写操作可能改变任何成员能看到的行集合，就在**同一事务**里把受影响成员的版本 `+1`；
- App 定期/在关键时机拉取自己的版本号，发现变大就清本地缓存并全量重拉。

## 2. 表结构

`schema.sql` 末尾新增（`getDb()` 每次打开库都会执行 `schema.sql`，旧库升级自动建表；`lib/perm-versions.ts` 另有 `CREATE TABLE IF NOT EXISTS` 懒建兜底）：

```sql
CREATE TABLE IF NOT EXISTS resource_perm_versions (
  member_id  TEXT NOT NULL,
  resource   TEXT NOT NULL,
  version    INTEGER NOT NULL DEFAULT 0,
  updated_at TEXT,
  PRIMARY KEY (member_id, resource)
);
```

| 列 | 含义 |
|---|---|
| `member_id` | 成员 id（`members.id`） |
| `resource` | 资源名；MVP 仅 `'trips'`（`PERM_RESOURCES` 常量约束，未来可追加） |
| `version` | 该成员该资源的权限版本号；**无行视为 0**；每次 bump +1 |
| `updated_at` | 最近一次 bump 的 ISO8601 UTC 时间（毫秒精度，`nowIso()`）；无行时为 `null` |

## 3. Bump 规则（MVP：`trips`）

| 写操作 | 是否 bump `trips` | 说明 |
|---|---|---|
| 行程 `visibility` 变化（`family → self` 收窄 / `self → family` 放宽） | ✅ 全员 +1 | 比较更新前后两行的归一化 visibility |
| 行程 `owner_id` 变化 | ✅ 全员 +1 | 旧 owner、新 owner 以及其他成员都 +1；目前无公开 API 可改 `owner_id`（请求体里的 `owner_id` 永远被忽略），但 `applyTripPermissionChange` 已按 before/after 比较预留 |
| 软删行程（`DELETE /api/trips/:id`） | ✅ 全员 +1 | 每次真实写库 +1 |
| 恢复行程（`POST /api/trips/:id/restore`，`restored=true`） | ✅ 全员 +1 | 与 UPDATE 同事务；唯一冲突等失败回滚不 bump |
| 重复恢复已活跃行（幂等 `restored=false`） | ❌ 不 bump | 没有写库 |
| 仅改标题 / 备注 / 日期 / 同行列表等（`visibility`、`owner_id` 未变） | ❌ 不 bump | `rev` 照常 +1，但权限版本不动 |
| 显式传相同 `visibility`（如 `family → family`） | ❌ 不 bump | 归一化后相等 |
| 新建行程 | ❌ 不 bump | 新行从未进入其他成员本地缓存，正常增量同步会带来；文档口径：**新建不 bump** |
| 同行（`trip_participants`）/ 回忆（`trip_memories`）的增删改 | ❌ 不 bump | 可见性只跟随父行程，不改变「某成员能否看到父行程」；若未来子表有独立可见性需扩展 |
| 写失败（缺失/过期 rev 409、非法 visibility 400、越权 403/404、事务内异常回滚） | ❌ 不 bump | 校验全部先于事务；UPDATE 与 bump 同事务，任一失败整体回滚 |

**受影响成员口径：全员 bump（含操作者本人）。** 即从 `members` 表读取当前全部成员（含 admin、含发起写入的成员本人），每人一行各自 `version = version + 1`（无行插入 `1`）。理由：安全兜底、宁多勿漏——操作者自己的其他设备缓存也需要失效，且老成员的可见集合可能因 owner 变更等规则扩散。各成员的行彼此独立存储、独立自增、独立读取；`bumpPermVersions(db, resource, memberIds?)` 保留定向 bump 扩展能力（仅测试/未来精细策略使用）。

**等价归一：** `visibility` 为 `NULL` / `''` 与 `'family'` 视为同一取值（与 `lib/trip-visibility.ts` 一致，不因补全历史行而误 bump）；未知取值与任何值都不等价（fail-closed 会触发 bump）。v1.7 迁移后的历史行通常是 `owner_id=NULL, visibility='family', rev=1`。

**事务性：** bump 均发生在业务写入所在的同一个 `db.transaction(...)` 内（better-sqlite3 同步事务，单进程串行）：`upsertTrip` 的 UPDATE/INSERT 分支、`softDelete` 的软删、`restoreRow` 的恢复。业务写入抛错时事务回滚，版本行不残留（测试覆盖：事务后段抛错 → visibility 与版本均回滚，`resource_perm_versions` 零行）。批量同步 `POST /api/trips/sync` 逐行各自成事务：成功一行 bump 一次、失败一行不 bump，与已落库的行严格一致。

**没有其它绕过路径：** 全仓 grep 确认 `trips` 的写入只经过 `sync.ts` 的 `upsertTrip` / 通用 `softDelete` / `restoreRow` 三处，全部已接入 bump。

## 4. 接口契约

### `GET /api/perm-versions`

- 鉴权：与其它 `/api/*` 相同，`X-API-Key` 头；未认证 / 无效 Key → `401`（`app.ts` 的 `onRequest authenticate` 统一拦截）。
- 身份：**只返回当前 API Key 对应成员自己的版本号**；不接受 `member_id` / `resource` 查询参数（传了也忽略），响应不回显可被利用的他人信息。
- 只读：仅注册 `GET`；`POST/PUT/DELETE` 返回 404，不影响版本号。

**200 响应（从未发生权限变化 / 新成员）：**

```json
{
  "versions": { "trips": 0 },
  "updated_at": { "trips": null }
}
```

**200 响应（已发生过权限变化）：**

```json
{
  "versions": { "trips": 3 },
  "updated_at": { "trips": "2026-12-20T13:45:00.123Z" }
}
```

| 字段 | 类型 | 说明 |
|---|---|---|
| `versions` | `Record<resource, number>` | 当前成员各资源的版本号；已知资源至少包含 `trips`，初始 `0` |
| `updated_at` | `Record<resource, string \| null>` | 当前成员各资源最近一次 bump 的时间（ISO8601 UTC），无则 `null` |

**401：** `{ "error": "unauthorized", ... }`（沿用现有鉴权中间件响应）。

**未改动：** `/api/sync` 响应结构与 `/api/auth/me`（`/api/me`）保持原样未动（避免破坏既有测试与旧端解析）；本接口是唯一新增入口。若 App 希望减少请求数，后续可在 `GET /api/sync` 外层附带 `perm_versions`，但需评估旧端兼容。

### 调用示例

```bash
curl -H "X-API-Key: $LIFEOS_API_KEY" https://<host>/api/perm-versions
```

## 5. App 端接入建议（本轮未改 app，仅契约与建议）

1. **持久化**：本地按成员 key 保存 `lastKnown = { trips: n }`；首次安装若无值，按 `0` 处理并照常全量拉取。
2. **何时拉取**：
   - App 回到前台（`AppLifecycleState.resumed`）时；
   - 每次正常同步（拉取 `/api/sync` 增量）完成后顺手拉一次（一次轻量 GET）；
   - 兜底：前台期间每 5 分钟轮询一次（家庭低频场景足够）。
3. **发现版本变化**（`server.versions.trips !== lastKnown.trips`，包括服务端重置为更小值等任何不等）：
   - 立刻把 `lastKnown.trips` 更新为服务端值；
   - **先清理本地 trips 缓存与所有派生摘要**（本地行程列表、城市/足迹统计、地图标记、周报/月报里缓存的行程摘要、AI 上下文缓存、以行程照片为源的本地缩略图缓存等）；
   - 再对 `trips`（以及 `trip-participants`、`trip-memories` 等跟随行程可见性的资源）做全量重拉（游标归零 / 无 since 的全量查询），不要只做增量。
   - 特别地：私人行程被隐藏后，即使服务端增量不会主动下发「删除」，清缓存 + 全量重拉也会自然把它从界面上移除。
4. **拉取失败 / 超时**：不要让旧缓存继续冒充最新权限数据——在行程/家庭足迹相关界面显示「权限更新中」占位（可保留骨架屏），延迟渲染缓存内容；网络恢复后重试拉取，成功后按第 3 步处理。
5. **操作后自检**：本端刚改过行程 visibility 后可直接 `lastKnown.trips = null` 触发一次全量重拉，或在响应后立即 GET 版本。由于全员 bump 含操作者本人，本端版本也会 +1，这是预期行为，不应回退。
6. **鉴权头**：与其它 API 相同使用 `X-API-Key`。

## 6. 扩展点（留给后续资源）

- `PERM_RESOURCES`（`server/src/lib/perm-versions.ts`）追加资源名；接口响应自动带出该资源的 `versions/updated_at`。
- 在新的受保护写路径事务内调用 `bumpPermVersions(db, '<resource>')`（全员）或传 `memberIds` 定向。
- 建议后续优先级：`trip_memories` 若未来独立可见性、照片/相册、家庭账单、日历等。

## 7. 已知局限与风险

- **仅覆盖 `trips`**：其它资源（报告快照、AI 摘要、搜索缓存等）尚未接入版本号；本轮是 MVP。
- **全员 bump 较粗**：任何一个家庭的行程权限变化都会让所有成员版本 +1，所有成员下次拉取都会清缓存 + 全量重拉。家庭规模小、行程数据少，成本可接受；宁多勿漏。
- **新建行程不 bump**：依赖正常增量同步把新行带给其他成员；若某端长期离线且只靠版本号判断，需同时保留 sync 游标同步（两条链路都要走）。
- **owner 变更无公开 API**：当前只能通过 `applyTripPermissionChange` 的 before/after 逻辑验证；未来新增「转让行程」接口时必须在同一事务内更新 `owner_id` 并调用该 helper（或直接 `bumpPermVersions`）。
- **删除的行程无法被恢复的例外**：目前没有硬删除（purge）接口；若未来新增硬删，需复用软删的 bump。
- **App 未接入**：在 App 实现第 5 节之前，旧手机缓存仍不会自动清理；服务端数据本身已按 P0 过滤。
- **接口是独立 GET**：不会随 `/api/sync` 自动下发；App 需按建议主动拉取。

## 8. 测试

新增 `server/test/perm-versions.test.ts`（7 个用例，自包含临时目录 + 空白 SQLite + 临时上传目录）：

1. 初始 `0` / `updated_at=null`；未认证与无效 Key → 401；仅 GET 可写方法 404/405 且不改变版本；
2. `family→self`、`self→family`、再次 `family→self` 均全员（含操作者）+1；仅改标题 / 显式传相同 visibility / 新建不 bump；乙越权放宽甲私人行程 404 不 bump；
3. 历史无 owner 的 family 行：仅补备注（未传 visibility）不 bump、owner_id 保持 NULL；首次收窄 `self` 全员 +1；无 owner 的 `self` 行对所有人不可见；
4. 纯函数 `tripPermissionChanged` 边界；模拟 owner 由甲变更为乙：`applyTripPermissionChange` 触发且旧 owner / 新 owner / 其他成员都 +1；旧 owner 后续编辑 403 不 bump、新 owner 改备注 200 不 bump；
5. 软删 / 恢复各 +1；非 owner 软删 403、非 owner 恢复 404 均不 bump；重复恢复活跃行幂等 `restored=false` 不 bump；同行 / 回忆写入不 bump；
6. 缺失 / null / 空串 / 非整数 / 过期 rev → 409 `rev_conflict` 不 bump，非法 visibility → 400 不 bump，非 owner 改范围 403 不 bump；事务后段抛错回滚：trips 行完全复原且 `resource_perm_versions` 零行；
7. 全员口径各成员四条独立行；定向 `bumpPermVersions(db,'trips',[甲])` 只影响甲；`?member_id=` 不能读他人；新成员默认 0，下一次权限变化时新成员 1、既有成员各自 +1。

运行结果（2026-12-20）：

```text
cd "D:\AI AL\lifeos\server"
npx tsx --test test/perm-versions.test.ts
ℹ tests 7 / pass 7 / fail 0
```

整库回归与类型检查结果见交付回报（`npx tsx --test test/*.test.ts`、`npx tsc --noEmit`）。
