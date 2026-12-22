# LifeOS v1.9 · server-events 交付说明（§4.1 事件总线 / §4.2 SSE / §4.3 C4 家庭聊天）

> 负责代理：`server-events`。范围：`server/src/lib/event-bus.ts`、`server/src/routes/events.ts`、`server/src/routes/family-chat.ts`、`server/src/lib/sync.ts`、`server/src/lib/resources.ts`、`server/src/lib/rules.ts`、`server/src/lib/perm-versions.ts`、`server/scripts/check-v19-chat-c4.mts`、本文件、`docs/v18/patch-requests/server-events.md`。
> 未改动：`db/schema.sql`、`db/index.ts`、`app.ts`、`modules/v17/handoffs.ts`、`lib/payment-events.ts`（由 lead 应用，见 §8）。

## 1. 改动清单

| 文件 | 改动 |
|---|---|
| `server/src/lib/event-bus.ts`（新建） | 单进程同步事件总线；事务提交后派发；`automation_runs` 幂等落账；`familyMessageEvent` / `taskHandoffEvent` 构造器 |
| `server/src/routes/events.ts`（新建） | `registerEventRoutes(app)` + `GET /api/events/stream`（SSE），`emitSseToMembers` 等导出 |
| `server/src/routes/family-chat.ts`（新建） | `registerFamilyChatRoutes(app)`：unread / read / convert 三个路由 |
| `server/src/lib/sync.ts` | `upsertMessage` 支持新列与校验；family_messages 写入/置顶/编辑/删除/恢复后经 `publishAfterCommit` 发 `family_message` 事件；行返回走 `decorateFamilyMessageRow` |
| `server/src/lib/resources.ts` | family_messages `fields`/`allColumns` 纳入 `reply_to_id, mentions_json, linked_entity_type, linked_entity_id`；导出 `decorateFamilyMessageRow`、`resolveLinkedStatus`、`FAMILY_MESSAGE_SERVER_MANAGED_FIELDS` |
| `server/src/lib/rules.ts` | 接入事件驱动规则（3 条）+ `automation_runs` 幂等；既有定时规则 `runAutomationRules` 保留并在入口确保订阅（事件驱动 + 定时兜底双模式） |
| `server/src/lib/perm-versions.ts` | `bumpPermVersions` 在事务内为每个成员版本行发 `permission_bump`（提交后派发；回滚不发） |
| `server/scripts/check-v19-chat-c4.mts`（新建） | 107 项验收（事件总线 / SSE 真 HTTP 流 / 聊天 C4） |
| `docs/v18/patch-requests/server-events.md` | 跨 scope patch 请求（P0 索引回归 + P1 app.ts 注册 + P2/P3 事件写入点）；**P0–P3 均已被 lead 应用** |

## 2. 事件总线 `server/src/lib/event-bus.ts`

### 2.1 导出 API

```ts
type LifeOsEvent = { type: string; memberIds?: string[]; resourceType?: string; resourceId?: string; version?: number; payload?: Record<string, unknown> };

onEvent(listener): () => void        // 订阅，返回取消函数；别名 subscribe
offEvent(listener): void
emit(event): number                  // 立即同步派发（绕过事务队列，仅事务外/测试用）；别名 publish
installEventHooks(db): void          // 包装 db.transaction；幂等；publishAfterCommit/第一次调用也会自动装
isEventHooksInstalled(db): boolean
publishAfterCommit(db, event): boolean // ★ 业务写入用这个。别名 emitAfterCommit
flushPendingEvents(db) / discardPendingEvents(db)  // 仅手写原生 BEGIN/COMMIT 时需要
recordAutomationRun(db, eventKey, ruleName, status, payload?): boolean // INSERT OR IGNORE，返回是否首次写入
hasAutomationRun(db, eventKey): boolean
familyMessageEvent(row, action, extra?): LifeOsEvent
taskHandoffEvent(row, action): LifeOsEvent
listenerCount(): number
```

### 2.2 事务语义（核心保证）

- `publishAfterCommit(db, event)`：首次调用会**包装该 better-sqlite3 实例的 `db.transaction`**（保留原 `deferred/immediate/exclusive` 选项与 `db`/`safeIntegers` 等属性）。
  - 事务外调用：立即同步派发，返回 `true`。
  - 事务内调用：事件挂入当前事务作用域队列，返回 `false`；**事务函数正常返回且 COMMIT 真正成功后**（在 `db.transaction` 包装层里、最外层提交后）才统一按序派发。
  - 事务体抛错 → ROLLBACK，整个队列丢弃（含已经写入的 `automation_runs` 行一并回滚），异常照常上抛。
  - 嵌套事务（savepoint）：内层提交只把事件并入父作用域；内层回滚只丢弃内层事件；最外层回滚丢弃全部。
  - 监听器在提交后的派发过程中可安全开启新事务并继续 `publishAfterCommit`（如 `task_handoff` 监听器回写消息 `linked_entity_*` 再发 `family_message`），不会重入污染队列。
  - 监听器逐个 try/catch 隔离：单个监听器抛错只 `console.error`，不影响其它监听器与请求结果。
- 约束：项目内事务都走 `db.transaction(...)`；若以后出现手写 `BEGIN/COMMIT`，需自行在 COMMIT 后 `flushPendingEvents(db)`、ROLLBACK 后 `discardPendingEvents(db)`。

### 2.3 事件对象约定

- `memberIds`：`undefined` = 广播给全部在线成员（`family_message`：全家可见，发送者自己的其它标签页也要同步）；数组 = 只发给列出的成员（`task_handoff` 只发 owner+assignee；`permission_bump` 发被 bump 的成员）；`[]` = 无接收者。
- 事件 `payload` 允许带少量非敏感元数据（`action/seq/status/...`）；**不放消息正文、图片、标题、备注、金额**。
- `familyMessageEvent(row, action, extra?)`：`{ type:'family_message', resourceType:'family_message', resourceId:id, version:row.change_seq, payload:{ action, seq, owner_id, reply_to_id, mentions[], is_pinned, linked_entity_type, linked_entity_id, ...extra } }`（`payload.mentions` 只在进程内/规则可见，SSE 帧不透传，见 §3.3）。`action`: `created | edited | pinned | unpinned | deleted | restored | linked_update`。
- `taskHandoffEvent(row, action)`：`{ type:'task_handoff', memberIds:[owner_id, assignee_id], resourceType:'task_handoff', resourceId:id, version:row.version, payload:{ action, status, owner_id, assignee_id, source_type, source_id } }`。`action`: `offered | accepted | declined | withdrawn | completed`。

### 2.4 事件生产点一览

| 事件 | 写入点 | memberIds | 说明 |
|---|---|---|---|
| `family_message` | `sync.ts` `upsertMessage`（`created`；`pinned`/`unpinned`/`edited`） | 广播（undefined） | 事务提交后发；正文不进事件 |
| `family_message` | `sync.ts` `softDelete`（`deleted`）/ `restoreRow`（`restored`） | 广播 | 同上 |
| `family_message`（`linked_update`） | `rules.ts` 规则 `linked_message_status_sync` | 广播 | 交接状态变化后回写原消息 `linked_entity_*` 并广播；payload 额外带 `linked_status` |
| `family_message`（`linked_update`） | `family-chat.ts` convert（todo/shopping/ledger） | 广播 | payload 带 `linked_entity_type / linked_entity_id / linked_status` |
| `task_handoff` | `modules/v17/handoffs.ts` create（`offered`）/ respond（`accepted|declined|withdrawn|completed`），lead 已接入 | owner+assignee | 版本 = `row.version` |
| `reconcile_update` | `lib/payment-events.ts` `createPaymentEvent`（lead 已接入） | `[ownerId]` | `{ resourceType:'payment_event', resourceId, version:1, payload:{ status, kind } }` |
| `permission_bump` | `lib/perm-versions.ts` `bumpPermVersions` | 每个被 bump 的成员各一条 | 帧只含 `type/resourceType/resourceId/version`；`resourceType=resourceId=<resource>`，`version=<该成员新版本号>` |

## 3. SSE `GET /api/events/stream`（`server/src/routes/events.ts`）

### 3.1 握手与鉴权

- 鉴权沿用 `app.ts` 全局 onRequest `authenticate`：客户端必须带 **`X-API-Key` 请求头**；不接受 `?key=`/`?token=`（与现有除导出/仪表盘/ICS 外的路由一致）。无 Key / 错误 Key → 普通 `401` JSON，不建立流。
- 响应：`200` + `Content-Type: text/event-stream; charset=utf-8` + `Cache-Control: no-cache, no-transform` + `Connection: keep-alive` + `X-Accel-Buffering: no`（`reply.hijack()` 后直接写 `res`）。
- 连接建立立即写：`retry: 3000\n: connected\n\n`。
- 心跳：默认每 **25000 ms** 写 `: ping\n\n`；可用环境变量 `LIFEOS_SSE_HEARTBEAT_MS`（≥20）覆盖，仅测试用（`check-v19-chat-c4.mts` 用 80ms）。定时器 `unref()`，连接 `close`/`error` 或 `req.raw.aborted` 时移除订阅并清理定时器。

### 3.2 帧格式

```
event: <type>\n
data: {"type","resourceType","resourceId","version", ...白名单元数据}\n\n
```

- `data` 必含：`type`、`resourceType`（若事件有）、`resourceId`（若事件有）、`version`（若事件有 → 即 `change_seq` / 交接 `version` / 权限版本号）。
- 额外元数据**白名单**（来自事件 payload，仅标量）：`seq`、`action`、`linked_entity_type`、`linked_entity_id`、`linked_status`、`resource`、`status`、`handoff_status`。
- **不推送**：`content`、`image_url`、`author_name`、`mentions`（列表）、`owner_id`、`title`、`note`、`amount`、`category`、`reply_to_id`、`payload` 整体。即帧只用于「让客户端知道刷新什么」；具体内容由客户端按 `resourceId` / `after_seq` 拉取 `GET /api/messages`、`GET /api/task-handoffs` 等。
- 示例：
  - 新消息：`event: family_message` / `data: {"type":"family_message","resourceType":"family_message","resourceId":"<msgId>","version":42,"seq":17,"action":"created"}`（`linked_entity_*` 为 null 时也可能出现）
  - 交接：`event: task_handoff` / `data: {"type":"task_handoff","resourceType":"task_handoff","resourceId":"<handoffId>","version":2,"action":"accepted","status":"accepted"}`
  - 消息关联状态更新：`event: family_message` / `data: {...,"action":"linked_update","linked_entity_type":"handoff","linked_entity_id":"<handoffId>","linked_status":"accepted","seq":17}`
  - 权限：`event: permission_bump` / `data: {"type":"permission_bump","resourceType":"trips","resourceId":"trips","version":4}`
  - 核对：`event: reconcile_update` / `data: {"type":"reconcile_update","resourceType":"payment_event","resourceId":"<id>","version":1,"status":"pending"}`

### 3.3 路由与导出

- `registerEventRoutes(app)`（async；**已由 lead 在 `app.ts` 注册**）：`installEventHooks(getDb())` + `ensureAutomationRuleSubscriptions()` + `ensureSseBusSubscription()`，再注册 `GET /api/events/stream`。
- 导出：`emitSseToMembers(type, memberIds | undefined, data)`（返回写入的连接数；`undefined` 广播、`[]` 无人）、`forwardEventToSse(event)`、`getSseStats()` → `{ connections, members, byMember }`、`closeAllSseConnections()`、`ensureSseBusSubscription()`、`sseDataOf(event)`。
- **app 对接要点**：SSE 收到任何 `family_message`（含 `linked_update`）或 `task_handoff` 事件后，重新拉取对应资源（或 `GET /api/messages?after_seq=<最后 seq>` 增量）即可；不要期待帧里带正文或 mentions 列表。`permission_bump` → 重新拉取权限/共享相关查询。

## 4. 聊天 C4（`server/src/routes/family-chat.ts` + `sync.ts` + `resources.ts`）

### 4.1 family_messages 同步字段（`PUT/POST /api/messages`、`POST /api/messages/sync`、`GET /api/messages`、`GET /api/messages/:id`）

- 新列 `reply_to_id`、`mentions_json`（DB 默认 `'[]'`）、`linked_entity_type`、`linked_entity_id`。
- **push 输入**：
  - `mentions`（字符串数组）或 `mentions_json`（JSON 数组字符串，或数组）均可；服务端规范化：trim → 去空 → 去重 → `JSON.stringify(array)` 写入 `mentions_json`；都不传时默认 `'[]'`（旧客户端兼容）。非数组 / 非法 JSON / 元素非字符串 → `400 { error:'invalid_mentions' }`。
  - `reply_to_id`：允许 `null`/不传；字符串必须是当前**存在（未软删）**的其它 family_messages 行，否则 `400 { error:'invalid_reply_target' }`（不允许引用自己）。
  - `linked_entity_type`、`linked_entity_id` 为**服务端托管字段**（`FAMILY_MESSAGE_SERVER_MANAGED_FIELDS`），客户端 push 里的值被忽略，只由 `convert` / 规则写入。
- **返回/拉取行装饰**（`decorateFamilyMessageRow`，适用于 PUT 返回的 `row`、GET 单条 `row`、GET 列表 `rows`、`/sync` 结果对应的拉取）：
  - `mentions: string[]`（由 `mentions_json` 解析；坏数据降级 `[]`）
  - `reply_to`：`null`（无引用）| `{ id, unavailable:false, owner_id, author_name, content, image_url, seq, created_at }`（目标可见）| `{ id, unavailable:true, text:'原消息不可用' }`（目标已软删 / 不存在 / 不可见 —— **不泄漏已删原文**）
  - `reply_unavailable: boolean`（`reply_to?.unavailable === true`）
  - `linked_status: string | null`（实时 join：handoff → `task_handoffs.status`（`offered|accepted|declined|withdrawn|completed`）；todo → `open|completed`；shopping → `open|done`；ledger → `recorded|pending`；非 owner 读他人的私有实体 → `'linked'`；实体已软删 → `null`）
- 既有 seq 语义 / 置顶排序 / 软删 / 恢复 / `/sync` 行为不变。`sync.ts` 在 `family_message` 行事件里只带元数据。

### 4.2 `GET /api/family/chat/unread`

- 鉴权：同全局 `X-API-Key`；只能看调用者自己的游标。
- 200：`{ last_read_seq: number, unread_count: number, unread_seqs: number[], max_seq: number }`
  - `unread_seqs`：`SELECT seq FROM family_messages WHERE seq IS NOT NULL AND seq > last_read_seq AND owner_id != :me AND deleted_at IS NULL ORDER BY seq ASC`（严格升序；自己发的、已删的不计；`family_messages` 全家可见）。
  - `max_seq = COALESCE(MAX(seq),0)`（含软删除行，用于 clamp / 判断客户端是否落后）。
  - **初始化策略**：`member_chat_reads` 无行时 `last_read_seq = 0`（不回填历史：宁可显示未读让用户主动标记，也不静默吞掉老消息）。客户端首次进入会话后可调 `POST /read` 推进。

### 4.3 `POST /api/family/chat/read`

- body：`{ last_read_seq: number }`（必须 ≥0 整数；负数/小数/字符串/缺失/null → `400 { error:'validation_error' }`，不改游标）。
- 超过 `max_seq` → **clamp 到 `max_seq`**，`clamped:true`，返回 200（不报 400）。
- 单调：`INSERT ... ON CONFLICT(member_id) DO UPDATE SET last_read_seq = MAX(member_chat_reads.last_read_seq, excluded.last_read_seq)`；绝不回退。
- 200：`{ last_read_seq, previous_last_read_seq, advanced, clamped, max_seq, unread_count, unread_seqs }`（`advanced = 新值 > 旧值`；后两项为落库后的未读）。
- 仅能写调用者自己的 `member_id`（来自鉴权身份，body 无 member 字段）。

### 4.4 `POST /api/family/chat/messages/:id/convert`

长按消息转任务。body `{ target: 'handoff'|'todo'|'shopping'|'ledger', ... }`；任何可读该消息的成员都可发起，新实体 `owner_id = 调用者`。

- 响应（成功 `201` 首次 / 重复 `200` 幂等）：
  ```json
  { "created": true, "idempotent": false, "target": "handoff", "linked_entity_type": "handoff", "linked_entity_id": "<id>",
    "linked_status": "offered", "entity": { ...实体行... }, "message": { ...已装饰的消息行, "linked_entity_type":"handoff", "linked_entity_id":"<id>", "linked_status":"offered" } }
  ```
  重复请求：`{ created:false, idempotent:true, ...同一实体 }`。
- 错误：`400 validation_error`（非法 target / 参数缺失或非法）、`404 not_found`（消息不存在或已删除）、`409 already_linked`（消息已关联到其它存活实体，响应附 `linked_entity_type/linked_entity_id`；旧实体被软删后允许重转；同一 target 重复请求不是 409 而是 200 幂等）。
- 各 target：
  - **handoff**：`assignee_id` 必填（存在的其他成员，不能是自己）；`title?`（缺省 = 消息正文首行 ≤200，否则 `来自家庭聊天的任务`；上限 500）；`due_date?`（`YYYY-MM-DD`）；`note?`（≤5000）。写入 `task_handoffs`：`source_type='family_message'`, `source_id=<msgId>`, `status='offered'`, `version=1`，`owner_id=调用者`。**去重**：先查同 `owner_id + source_type='family_message' + source_id + deleted_at IS NULL` 的既有行（不限状态）→ 幂等返回；插入用 `INSERT OR IGNORE`（唯一索引 `ux_task_handoffs_source(owner_id, source_type, source_id) WHERE source_type='family_message' AND source_id IS NOT NULL AND deleted_at IS NULL` 兜底，需 lead 的 P0 修复已应用）；`changes=1` 才 `publishAfterCommit(taskHandoffEvent(row,'offered'))`。→ 规则 `linked_message_status_sync` 回写原消息并广播 `family_message.linked_update`（见 §5）。
  - **todo**：`title?`（缺省 `来自家庭聊天的待办`）、`due_date?`。`todos.source_type='manual'`、`source_key='family_message:<msgId>:<memberId>'`（唯一部分索引兜底）；软删的既有 todo 不复用（插入冲突/查询既有存活）：同消息重复请求返回既有。事务内回写消息 `linked_entity_type='todo'` 并 `publishAfterCommit(familyMessageEvent(fresh,'linked_update',{linked_entity_type:'todo',linked_entity_id,linked_status:'open'}))`。
  - **shopping**：`qty?`（字符串/数字）、`title?`（缺省消息正文/`来自家庭聊天的购物项`）。写 `shopping_items(owner_id=调用者, added_by=调用者, is_done=0)`；靠消息 `linked_entity_*` 指针去重（同事务同步，无竞态）；回写消息并广播 `linked_update`（`linked_status:'open'`）。
  - **ledger**：`amount` 必填正数（四舍五入到分）；`type?` 缺省 `'expense'`（`expense|income`）；`category?`（≤64）；`note?`（≤1000，缺省取消息正文）；`occurred_at?`。写 `transactions`：`owner_id=调用者`, `source='manual'`, `confirm_status='confirmed'`, `is_shared=0`（私有）, `kind='payment'`, `dedup_hash='family_message:<msgId>:<memberId>'`（唯一索引兜底）；`INSERT OR IGNORE`；回写消息并广播 `linked_update`（`linked_status:'recorded'`）。重复请求即使金额不同也幂等返回既有交易。
- 交接后续状态：沿用既有 `POST /api/task-handoffs/:id/respond`（`accept/decline/withdraw/complete`）；**不要**新写路由。状态变化 → `task_handoff` 事件 → 规则回写原消息 `linked_entity_*` + 广播 `family_message.linked_update`；同时任意时刻 `GET /api/messages` / `GET /api/messages/:id` 都按 `linked_entity_*` 实时 join 返回最新 `linked_status`（两条路径互为兜底，客户端丢事件也能拉到最新）。

## 5. 规则接入（`server/src/lib/rules.ts`）

既有定时规则（`runAutomationRules`：订阅到期提醒、到期任务、周期记账等）保持原样，入口加 `ensureAutomationRuleSubscriptions()` 保证定时兜底路径也会订阅。新增事件驱动规则（幂等订阅，`handleAutomationEvent(event)` 可单独调用）：

| 规则名（导出常量） | 触发事件 | 行为 / `automation_runs.event_key` |
|---|---|---|
| `RULE_HANDOFF_COMPLETED = 'handoff_completed_audit'` | `task_handoff` 且 `action==='completed'` 或 `status==='completed'` | 幂等审计记录：`event_key = task_handoff:completed:<handoffId>:v<version>`，`status='applied'`，payload 含 `resource_type/resource_id/version/action/status/owner_id/assignee_id/source_type/source_id`；重放/重复事件不新增、不重复生成任务或账单 |
| `RULE_LINKED_MESSAGE_SYNC = 'linked_message_status_sync'` | `task_handoff` 且 `payload.source_type==='family_message'` 且有 `source_id` | 事务内查原消息（存在、未删、且 `linked_entity_id` 为空或等于该 handoff）→ `UPDATE family_messages SET linked_entity_type='handoff', linked_entity_id=?, updated_at=?`（触发器推进 `change_seq`）→ 提交后 `publishAfterCommit(familyMessageEvent(fresh,'linked_update',{linked_entity_type:'handoff',linked_entity_id,linked_status:<handoff status>,handoff_id,handoff_status}))`。该规则本身每事件执行（状态同步是幂等的 UPDATE，不写 `automation_runs`；审计由上一行负责） |
| `RULE_RECONCILE_WATCH = 'reconcile_pending_watch'` | `reconcile_update` 且 `payload.status` 为 `pending`/`recorded` | 幂等记录待核对观察：`event_key = reconcile_update:<paymentEventId>`，`status='applied'`，payload 只含 `resource_type/resource_id/status/kind/member_ids`（不含金额/对方等敏感信息）；事件重放不重复写 |
| `RULE_FAMILY_MENTION = 'family_mention_watch'` | `family_message` 且 `action==='created'` 且 `payload.mentions` 为非空数组 | 幂等记录提及观察：`event_key = family_message:mention:<messageId>`（「@ 提醒」的客户端推送由 SSE `family_message.created` 帧触发，客户端按需拉取消息获取 mentions；帧本身不携带 mentions 列表） |

- 订阅入口：`ensureAutomationRuleSubscriptions()`（幂等；`registerEventRoutes`、`registerFamilyChatRoutes`、`runAutomationRules` 都会调用）；`isAutomationRuleSubscribed()` 供测试。
- 任何规则处理器异常都被 try/catch 记录（`[rules] automation event handler failed for "<type>":`），不影响写入请求结果。
- 限制：`reconcile_update` / `family_message` 两条规则当前是**幂等审计/观察记录**（真实写入 `automation_runs`，可验证、可重放）；真正的提醒消费端（如生成提醒/推送）由 app/简报侧读取 `automation_runs` 或走 SSE，未在本 scope 新建额外提醒表（避免越界 DDL）。交接完成审计 + 原消息状态同步是端到端真实副作用。

## 6. 验证结果（2026-12-20，Windows，`D:\AI AL\lifeos\server`）

| 命令 | 结果 |
|---|---|
| `npx tsc --noEmit` | 通过（exit 0，无输出） |
| `npx tsx scripts/check-v19-chat-c4.mts` | **107/107 PASS**（临时 SQLite `mkdtempSync` + `DB_PATH`，不触碰 `data/lifeos.db`；使用真实 `buildApp()` + `app.listen(port:0)` 起临时 HTTP 服务做 SSE 流式验证；脚本启动时已确认 `app.ts` 已注册两路由——不再出现 NOTE 自注册） |
| `npx tsx --test test/*.test.ts` | **55 tests / 55 pass / 0 fail** |
| `npx tsx scripts/check-sync.mts` | **78/78 PASS** |
| `npx tsx scripts/check-v17-p13.mts` | **84/84 PASS**（lead 收窄唯一索引后） |
| `npx tsx scripts/check-v17-core.mts` | 128/128 PASS |
| `npx tsx scripts/check-recurring-logic.mts` | 27 passed, 0 failed |
| `npx tsx scripts/check-txn-rules.mts` | 31 passed, 0 failed |
| `npx tsx scripts/check-payment-events.mts` | 35/35 PASS（lead 已接入 `reconcile_update`） |
| `npx tsx scripts/check-recurring.mts` | 26 passed, **1 failed** —— 非本 scope：`transactions：fields ...` 期望的字段列表未含 `is_shared`（`resources.ts` 中 transactions `fields` 已由记账/核对侧加入 `is_shared`，而 `scripts/check-recurring.mts:322` 与 `:332` 的期望数组是旧版）。已告知 lead；不影响本 scope 任一功能 |

`check-v19-chat-c4.mts` 覆盖点（与方案 T20 对应）：
1. 事件总线：无事务同步派发；事务内不派发（`db.inTransaction===true`）；提交后（事务体返回 / COMMIT 时点）派发；抛错回滚不派发且 `automation_runs` 写入一并回滚；嵌套事务（savepoint）内层提交仍等最外层、外层回滚丢弃内层事件；监听器在提交后开新事务并继续派发；监听器隔离。
2. `recordAutomationRun` 首次 true / 重复 false / 仅一行；`reconcile_update` 与 `family_message` mention 规则重放只落一条 `automation_runs`。
3. SSE：无 Key / 错误 Key → 401（不建流）；`unread` 无 Key → 401；响应头 `text/event-stream` + `no-cache` + `X-Accel-Buffering: no`；3 成员连接订阅表统计；80ms 心跳收到 ≥2 次 `: ping`；`family_message.created` 广播 A/B/C、帧含 `type/resourceType/resourceId/version(=change_seq)/seq/action` 且**原始流不含正文/作者名/`content`/`mentions`/`payload`**；`task_handoff.offered` 仅 owner+assignee 收到（无关成员 A 收不到）、帧无 title/note/正文；`family_message.linked_update` 广播；断开后 `connections=0/members=0`、`closeAllSseConnections()===0`。
4. 聊天 C4：`PUT /api/messages` 首条 201 `inserted`；`mentions` 规范化去重去空（`['m-b','m-b',' m-c ','']` → `["m-b","m-c"]`）；旧客户端不传 → `[]`/`"[]"`；非法 mentions → 400 `invalid_mentions`；`reply_to_id` 不存在/指向自己 → 400 `invalid_reply_target`；`mentions_json` 别名输入；首行 seq 单调；`reply_to` 正常内联；未读 B/A/C 只计他人未删；已读推进 `advanced:true`、再提交 0 或更小值不回退、B 推进不影响 A/C 游标、超上限 clamp（`clamped:true`、200）、负数/小数/字符串/缺失/null → 400 且游标不变；删除 m1 后 m2 在单条读取 / 列表 / `after_seq` 增量拉取均返回 `reply_to:{id:'m1',unavailable:true,text:'原消息不可用'}` + `reply_unavailable:true` 且不泄漏已删原文；允许回复已删消息（返回占位）；已删他人消息不计未读；`/api/messages/sync` 批量 20 条 → B `unread_count=20`、`unread_seqs` 20 个严格递增 seq、发送者 A 未读 0；转 handoff 201 + `source_type/source_id/status=offered` + 消息回写 `linked_entity_*` + `linked_status=offered`；重复请求 200 `created:false/idempotent:true` 同一 id、DB 仅 1 条；`INSERT OR IGNORE` 重复 push `changes=0`；`POST /api/task-handoffs` 同来源重复 409 `duplicate` 返回既有行；已关联后再转 todo → 409 `already_linked`；C accept（v1→v2）→ SSE `linked_status:accepted` + GET join `accepted`；B complete（v2→v3）→ `linked_status:completed` + 列表 join `completed`；`automation_runs` `handoff_completed_audit` 一条；重放完成事件两次审计仍一条、交接表不新增；todo/shopping/ledger 各自首次 201 + 重复 200 幂等 + DB 仅一条（shopping 他人重复转也返回既有；ledger 重复请求金额不同也幂等且金额保持 28.5；非 owner 读私有 ledger 消息只见 `linked_status:'linked'`）；已删消息 convert → 404；todo 缺 assignee / ledger 缺 amount / amount≤0 → 400；`permission_bump` 回滚不推版本不变、提交后各被 bump 成员收到 1 条只含 `type/resourceType/resourceId/version`、version 与各自 DB 行一致。

## 7. 限制与已知事项

- **单进程内存态**：事件总线监听器、SSE 连接表、事务作用域栈均在进程内；多实例部署需外部 pub/sub（当前 LifeOS 单进程 SQLite，不涉及）。
- **进程重启** SSE 客户端会断线（3s `retry` 自动重连）；断线期间的事件不补发 → 客户端重连后应做一次全量/增量拉取（`GET /api/messages?after_seq=`、`GET /api/task-handoffs`）。
- `reply_to` 占位只对软删/不存在/不可见目标生效；`family_messages` 为全家可见，无逐人可见性。
- `GET /api/messages` 的既有查询参数（`limit`/`after_seq` 等）未改变，只是返回行多了装饰字段。
- 事件里的 `payload.mentions` 仅进程内/规则可见；SSE 帧不含 mentions 列表与 `owner_id`，客户端需按 `seq/resourceId` 拉取。若 app 希望帧内带 mentions/`owner_id` 以直接本地弹「@我」提示，可在 `routes/events.ts` 的 `FORWARDED_PAYLOAD_KEYS` 增加（注意：`owner_id` 非敏感，`mentions` 为成员 ID 列表非正文；当前为最保守策略未加）。
- `convert` 到 `shopping_items` 的实体无 `source_key` 列（不在本 scope 改 DDL），去重靠原消息 `linked_entity_type/id` 指针 + 同进程同步事务；跨进程并发写不在当前部署形态内。
- `todo` 的 `source_type` 受 CHECK 约束不含 `family_message`，故用 `source_type='manual'` + `source_key='family_message:<msgId>:<memberId>'` 去重。
- `check-recurring.mts` 1 项失败为记账侧 `transactions.fields` 新增 `is_shared` 后的旧期望（见 §6 末行），需要拥有该测试的代理把 `is_shared` 加入两处期望数组。

## 8. Patch requests（`docs/v18/patch-requests/server-events.md`）状态

| 编号 | 文件 | 内容 | 状态 |
|---|---|---|---|
| P0 | `db/schema.sql`、`db/index.ts` | `ux_task_handoffs_source` 宽谓词破坏 v17 既有业务键去重（`diffDue`、`declined/withdrawn` 重建）：收窄为 `WHERE source_type = 'family_message' AND source_id IS NOT NULL AND deleted_at IS NULL`，旧库先 `DROP INDEX IF EXISTS ux_task_handoffs_source` 再重建 | ✅ lead 已应用（v17 55/55、p13 84/84） |
| P1 | `src/app.ts` | 注册 `registerEventRoutes(app)` 与 `registerFamilyChatRoutes(app)`（`registerSummarizeRoutes` 紧随） | ✅ lead 已应用 |
| P2 | `modules/v17/handoffs.ts` | create/respond 提交后 `publishAfterCommit(taskHandoffEvent(...))` | ✅ lead 已应用 |
| P3 | `lib/payment-events.ts` | `createPaymentEvent` 新建 `pending/recorded` 时 `publishAfterCommit(reconcile_update)` | ✅ lead 已应用 |

无其它 DDL 请求：仅使用 CONTRACT §1 提供的 `family_messages` 新列、`member_chat_reads`、`automation_runs`、`task_handoffs.source_type/source_id` 与 `ux_task_handoffs_source`。
