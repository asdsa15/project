# patch-request — server-v20（给 lead 的精确 diff）

本代理未改任何共享文件。以下 §1、§2 为**阻塞项**（不接则 v2.0 端点 404、到期提醒不会自动触发）；§3 为**可选**（App 离线增量同步）。

新增文件（已落盘，无需 lead 改动）：
- `server/src/modules/v20/{shared,asset-maintenance,family-memories,family-weekly,index}.ts`
- `server/src/jobs/asset-maintenance-schedule.ts`
- `server/scripts/check-v20-assets-memories.mts`

无需改动的共享文件：
- `server/src/db/schema.sql` / `server/src/db/index.ts`：`asset_maintenance_plans`、`asset_maintenance_logs`、`asset_documents` 三表及 `migrateV18` 已由 lead 写好，直接用。
- `server/src/db/fts.ts`：`asset_documents` 源（`FTS_ENTITY_TYPES` / `FTS_ENTITY_LABELS` / `SOURCES` 末尾，含 `visibility/owner` 过滤）已由 server-ai 合入，无需补丁。
- 未新增 SSE 事件类型（复用 `task_handoff`），`lib/event-bus.ts` 无需改动。

---

## §1 阻塞：`server/src/app.ts` 注册路由（+2 行）

在 `import { registerV17Routes } from './modules/v17/index.js';`（现第 10 行）之后新增一行 import；在 `await registerSummarizeRoutes(app);`（现第 592 行）之后、`return app;` 之前调用一次。

```diff
--- a/server/src/app.ts
+++ b/server/src/app.ts
@@ -8,6 +8,7 @@
 import { registerMediaRoutes } from './routes/media.js';
 import { registerResourceRoutes } from './routes/resources.js';
 import { registerV17Routes } from './modules/v17/index.js';
+import { registerV20Routes } from './modules/v20/index.js';
 import { registerActions } from './routes/actions.js';
 import { registerAiRoutes } from './routes/ai.js';
 import { registerAiSettings } from './routes/ai-settings.js';
@@ -589,6 +590,7 @@
   await registerEventRoutes(app);
   await registerFamilyChatRoutes(app);
   await registerSummarizeRoutes(app);
+  registerV20Routes(app);
 
   return app;
 }
```

`registerV20Routes(app: FastifyInstance): void` 同步注册以下 11 个路由模式 / 12 个方法+路径组合（在 `buildApp()` 内、鉴权 onRequest 钩子之后调用；全部走 `req.member`，无新鉴权逻辑）：
- `GET /api/assets/:assetId/maintenance`
- `POST /api/assets/:assetId/maintenance-plans`
- `PUT /api/assets/maintenance-plans/:planId`、`PATCH /api/assets/maintenance-plans/:planId`
- `DELETE /api/assets/maintenance-plans/:planId`
- `POST /api/assets/maintenance-plans/:planId/complete`
- `GET /api/assets/:assetId/documents`、`POST /api/assets/:assetId/documents`
- `DELETE /api/assets/documents/:id`
- `GET /api/family/memories/feed`
- `GET /api/reports/family/weekly`

> 注：与既有路由无冲突：`/api/reports/family/weekly` 为静态路径，优先于 `/api/reports/:id`（Fastify 静态段优先）；`/api/family/memories/feed` 与 `/api/family/messages*` 不冲突。合入后建议跑 `npx tsx scripts/check-v20-assets-memories.mts`（脚本检测到路由已注册就不再自注册，走真实接线）与 `npx tsx --test test/*.test.ts`、`scripts/check-sync.mts`。

合入后 `check-v20` 中“进程内自注册”分支自动失效（因为路由已存在），无需改脚本。

---

## §2 阻塞：`server/src/index.ts` 挂载资产维护到期扫描 cron（+3 行）

`server/src/jobs/asset-maintenance-schedule.ts` 已就绪：每日 `15 8 * * *`（`Asia/Shanghai`）调 `runAssetMaintenanceDue(getDb())`；`start` 幂等（重复调用不会重复建任务），`stop` 安全（未启动为空操作）。与 server-vision-report 对 `index.ts` 的既有改动（若已合入）互不冲突——只需在对应 import / shutdown / listen 段各追加一行。

```diff
--- a/server/src/index.ts
+++ b/server/src/index.ts
@@ -6,6 +6,7 @@
 import { startRulesSchedule, stopRulesSchedule } from './jobs/rules-schedule.js';
 import { startRecurringSchedule, stopRecurringSchedule } from './jobs/recurring-schedule.js';
 import { startPersonalBriefingSchedule, stopPersonalBriefingSchedule } from './lib/briefing.js';
+import { startAssetMaintenanceSchedule, stopAssetMaintenanceSchedule } from './jobs/asset-maintenance-schedule.js';
 
 async function main(): Promise<void> {
   getDb(); // 建库 + 执行 schema
@@ -20,6 +21,7 @@
     stopRulesSchedule();
     stopRecurringSchedule();
     stopPersonalBriefingSchedule(); // v1.8 按成员 briefing_time 的 personal_digest 预生成
+    stopAssetMaintenanceSchedule(); // v2.0 资产维护到期扫描
     await app.close();
     closeDb();
     process.exit(0);
@@ -36,6 +38,7 @@
     startRulesSchedule(app.log);
     startRecurringSchedule(app.log);
     startPersonalBriefingSchedule(app.log); // v1.8 融合型晨间行动简报：按成员 briefing_time 静默预生成
+    startAssetMaintenanceSchedule(app.log); // v2.0 资产维护到期扫描（每日 08:15 Asia/Shanghai）
   } catch (err) {
     app.log.error(err);
     process.exit(1);
```

说明：
- 若 lead 倾向不挂进程内 cron，可改为在既有调度器/运维脚本里每日调用 `runAssetMaintenanceDue(getDb())`（纯函数导出，幂等）；但至少需要一个触发点。
- 到期提醒写入 `task_handoffs(source_type='asset_maintenance', status='offered')` + `automation_runs(event_key='asset_maintenance:<planId>:<next_due_date>:<thresholdDays>')`，并发布既有 `task_handoff` SSE 事件（仅 owner+assignee）。`task_handoffs` 已有唯一部分索引 `ux_task_handoffs_source` 仅约束 `source_type='family_message'`，不影响 `asset_maintenance`。

---

## §3 可选（非阻塞）：App 离线增量同步注册 `asset_maintenance_plans` / `asset_documents`

现状：App 尚未消费这三个新表；`resources.ts`/`sync.ts` 未注册它们，App 可先用 §1 的 REST 端点。
若 App 需要走 `/api/resources/*` + `/api/sync` 增量同步，需 lead 改 3 个共享文件（新增 2 条资源定义 + 2 处过滤特判 + 2 条 change_seq 表项）。**`asset_maintenance_logs` 不建议注册**（append-only，无 `updated_at`/`deleted_at`，走 `GET /api/assets/:assetId/maintenance` 的 `logs` 读取即可）。

### 3.1 `server/src/lib/resources.ts`：在 `trip-memories` 定义之后、`] as const;` 之前追加

```diff
--- a/server/src/lib/resources.ts
+++ b/server/src/lib/resources.ts
@@ -483,6 +483,27 @@ export const RESOURCES: readonly ResourceDef[] = [
     orderBy: 'created_at ASC',
     required: ['trip_id'],
   },
+  // v2.0：资产周期维护计划（只读同步；写入请走 REST：POST/PUT/PATCH/DELETE /api/assets/... + complete）
+  {
+    path: 'asset-maintenance-plans',
+    table: 'asset_maintenance_plans',
+    visibility: 'shared',
+    writable: false,
+    fields: [
+      'asset_id', 'owner_id', 'title', 'schedule_type', 'interval_days', 'next_due_date', 'last_done_at',
+      'default_assignee_id', 'notes',
+    ],
+    orderBy: 'next_due_date ASC',
+    enums: { schedule_type: ['fixed_interval', 'after_completion'] },
+  },
+  // v2.0：资产票据/说明书文档（只读同步；实际按 visibility/owner 过滤，见 sync.ts 特判）
+  {
+    path: 'asset-documents',
+    table: 'asset_documents',
+    visibility: 'shared', // 占位：self 文档必须仅 owner 可见 → sync.ts visibilityClause/recycleVisibility 特判
+    writable: false,
+    fields: ['asset_id', 'owner_id', 'title', 'doc_type', 'file_url', 'ocr_summary', 'visibility'],
+    orderBy: 'created_at DESC',
+    enums: { doc_type: ['invoice', 'manual', 'warranty', 'repair'], visibility: ['family', 'self'] },
+  },
 ] as const;
```

### 3.2 `server/src/lib/sync.ts`：`visibilityClause` 与 `recycleVisibility` 各加一条 `asset_documents` 特判

必须加：若只按 `visibility: 'shared'` 处理，`self` 文档会经 `/api/resources/asset-documents`、`/api/resources/asset-documents/:id`、`/api/sync` 泄露给其他成员。`sync.ts` 中 `getRow`、`list`、`recycle` 均走这两个函数（`visibilityClause` 在 32-52 行；`recycleVisibility` 在 1294-1310 行）。

```diff
--- a/server/src/lib/sync.ts
+++ b/server/src/lib/sync.ts
@@ -35,6 +35,11 @@ function visibilityClause(def: ResourceDef, member: Member): { sql: string; para
   if (def.table === 'trip_participants' || def.table === 'trip_memories') {
     return tripChildVisibilityWhere(member.id);
   }
+  if (def.table === 'asset_documents') {
+    // v2.0：family 文档全家可见；self 文档仅上传者本人可见（与 /api/assets/:id/documents 口径一致）
+    return { sql: "(visibility = 'family' OR (visibility = 'self' AND owner_id = ?))", params: [member.id] };
+  }
   switch (def.visibility) {
     case 'shared':
       return { sql: '1=1', params: [] };
@@ -1296,6 +1301,10 @@ function recycleVisibility(def: ResourceDef, member: Member): { sql: string; para
   if (def.table === 'trips' || def.table === 'trip_participants' || def.table === 'trip_memories') {
     return visibilityClause(def, member);
   }
+  if (def.table === 'asset_documents') {
+    return { sql: "(visibility = 'family' OR (visibility = 'self' AND owner_id = ?))", params: [member.id] };
+  }
   switch (def.visibility) {
     case 'shared':
       return { sql: '1=1', params: [] };
```

（两条资源均 `writable: false`，不进入 `validateOwnerForWrite` / 写路径；`/api/sync` 事件推送按 `visibilityClause` 过滤可见行。若 App 还需要“资产删除后其文档从同步端一并不可见”，只需再在 `visibilityClause` 的 `asset_documents` 分支追加父资产存在性判断，或直接依赖 `asset_documents.deleted_at` 软删。）

### 3.3 `server/src/db/index.ts`：`SYNC_TABLES`（现 101-143 行）末尾追加两行，使 change_seq 触发器/列被创建

```diff
--- a/server/src/db/index.ts
+++ b/server/src/db/index.ts
@@ -140,6 +140,8 @@ const SYNC_TABLES: ReadonlyArray<{ table: string; pk: readonly string[] }> = [
   { table: 'task_handoffs', pk: ['id'] },
   { table: 'trip_participants', pk: ['trip_id', 'member_id'] },
   { table: 'trip_memories', pk: ['id'] },
+  { table: 'asset_maintenance_plans', pk: ['id'] },
+  { table: 'asset_documents', pk: ['id'] },
 ];
```

> 追加后需确认 `migrateChangeSeq`（`db/index.ts:171` 起）对无 `updated_at` 列的表无依赖：`changeSeqTriggerSql` 只用主键与 `change_seq`，上述两表均有 `id/created_at/updated_at/deleted_at`，安全。合入后跑 `npx tsx scripts/check-sync.mts` 验证 78 项不回归。

---

## §4 给 lead 的合入检查清单

1. `app.ts`：+import `registerV20Routes`，+调用（§1）。
2. `index.ts`：+import `startAssetMaintenanceSchedule, stopAssetMaintenanceSchedule`，shutdown +stop，listen 后 +start（§2）。
3. （可选）`resources.ts` / `sync.ts` / `db/index.ts`（§3）。
4. 跑验证：`cd server && npx tsc --noEmit && npx tsx scripts/check-v20-assets-memories.mts && npx tsx --test test/*.test.ts && npx tsx scripts/check-sync.mts`。
5. 若合入时 `app.ts` / `index.ts` 行号已被其他代理改动，按上下文（`registerSummarizeRoutes(app);` 之后、`startPersonalBriefingSchedule(app.log);` 之后、`stopPersonalBriefingSchedule();` 之后、`import ... from './lib/briefing.js';` 之后）插入即可。
