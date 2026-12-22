# server-events 的跨 scope patch 请求（请 lead 应用）

> **状态（2026-12-20 23:10，lead 已确认应用）**：P0（索引谓词收窄 + DROP 重建）、P1（app.ts 注册两路由 + summarize）、P2（handoffs 发 `task_handoff`）、P3（payment-events 发 `reconcile_update`）均已由 lead 应用。应用后回归：`test/*.test.ts` 55/55、`check-v17-p13.mts` 84/84、`check-v19-chat-c4.mts` 107/107（真实 app.ts 注册，无临时补注册）。以下内容保留作记录。

以下文件不在 server-events 独占 scope 内，由 lead 应用（均为纯增量，不改既有行为）。
如果暂时没应用：`GET /api/family/chat/unread|read|convert` 与消息的 `reply_to / linked_status` 字段、SSE 订阅、`reconcile_update` 规则都可不依赖这些 patch 工作；只有「handoffs / payment-events 写入点自动发事件」依赖 P2/P3。

## P0【必须，回归阻断】`ux_task_handoffs_source` 唯一索引范围过宽，破坏既有 v17 去重语义

**现象**：`npx tsx --test test/v17.test.ts` 中 `task-handoffs 重复待交接：业务键 (source_type, source_id, due_date) 冲突 → 409 duplicate，终态/软删后放行` 失败：`diffDue`（同 owner/source_type/source_id、不同 due_date）插入时抛
`SqliteError: UNIQUE constraint failed: task_handoffs.owner_id, task_handoffs.source_type, task_handoffs.source_id`（handoffs.ts:177），路由返回 500。

**原因**：v17 既有业务键是 `(source_type, source_id, due_date)`（不含 assignee/owner，见 `test/v17.test.ts:648-739`），且 `declined/withdrawn` 后允许重建；
lead 新增的索引 `WHERE source_id IS NOT NULL AND deleted_at IS NULL` 覆盖所有 source_type 且不分 status/due_date，导致：
- 同 owner 同 `task` 来源、不同 `due_date` 被唯一索引拦截；
- `declined` / `withdrawn` 后重建同 `source_type/source_id` 被拦截。

**请求修改**（`server/src/db/schema.sql:1064-1067` 与 `server/src/db/index.ts:636-644`）：唯一约束只对 `family_message` 来源生效，并在旧库上先 DROP 再建（否则 `IF NOT EXISTS` 不会替换旧索引）：

```sql
DROP INDEX IF EXISTS ux_task_handoffs_source;
CREATE UNIQUE INDEX IF NOT EXISTS ux_task_handoffs_source
  ON task_handoffs(owner_id, source_type, source_id)
  WHERE source_type = 'family_message' AND source_id IS NOT NULL AND deleted_at IS NULL;
```

`db/index.ts` 里保持 try/catch 降级 `ix_task_handoffs_source`。`server-events` 侧（`routes/family-chat.ts` convert、`scripts/check-v19-chat-c4.mts`）的去重语义与上述索引一致：同一 owner 对同一消息的转换只要未软删即幂等返回既有行（与交接状态无关）；v17 通用 `task` 来源仍由 handoffs.ts 业务键检查负责。

在 lead 应用前：新脚本 `check-v19-chat-c4.mts` 107/107 通过不受影响（只用了 `family_message` 来源）；但 `test/v17.test.ts` 有 1 项会因该索引失败。

## P1 `server/src/app.ts`：注册新路由

```ts
// 顶部 import 区
import { registerEventRoutes } from './routes/events.js';
import { registerFamilyChatRoutes } from './routes/family-chat.js';

// buildApp() 内、await app.ready()/return app 之前（建议紧跟 registerResourceRoutes / registerSharingRoutes 之后）
await registerEventRoutes(app);      // GET /api/events/stream（+ 订阅 SSE 转发 / 注册事件规则 / 安装事务提交后派发钩子）
await registerFamilyChatRoutes(app); // GET /api/family/chat/unread · POST /api/family/chat/read · POST /api/family/chat/messages/:id/convert
```

必须在 `app.addHook('onRequest', authenticate…)` 之后注册，这样与既有路由同一套 `X-API-Key` 鉴权与限流。
两个 `register*` 都是 `async`，重复调用会抛 Fastify 重复路由错误，只注册一次。

## P2 `server/src/modules/v17/handoffs.ts`：交接写入后发 `task_handoff` 事件

```ts
// import 区
import { publishAfterCommit, taskHandoffEvent } from '../../lib/event-bus.js';

// 第 174 行 create：`const row = run();` 之后、`reply.code(201)` 之前加
publishAfterCommit(db, taskHandoffEvent(row as unknown as Record<string, unknown>, 'offered'));

// 第 252 行 respond：`const result = respondTxn();` 之后加
if (result.status === 200) {
  const fresh = (result.payload as { row?: Record<string, unknown> }).row;
  if (fresh) publishAfterCommit(db, taskHandoffEvent(fresh, body.action));
}
```

- `taskHandoffEvent(row, action)` 返回 `{ type:'task_handoff', memberIds:[owner_id, assignee_id], resourceType:'task_handoff', resourceId:id, version, payload:{ action, status, owner_id, assignee_id, source_type, source_id } }`（不含 title/note 正文）。
- `result.payload` 是 `{ row: fresh }`（respond 的 200 返回体）。
- 事件在 `db.transaction` 提交成功后才会派发；若该交接是 `source_type='family_message'`，规则处理器会给原消息所有者/全员推 `family_message` 的 `linked_update` 事件（正文不推）。

## P3 `server/src/lib/payment-events.ts`：新支付事件发 `reconcile_update`

`createPaymentEvent`（约 505 行）：

```ts
// import 区
import { publishAfterCommit } from './event-bus.js';

// 原：return { created: true, event: toPaymentEventView(getEventById(db, ownerId, id)!) };
  const createdEvent = toPaymentEventView(getEventById(db, ownerId, id)!);
  if (createdEvent.status === 'pending' || createdEvent.status === 'recorded') {
    publishAfterCommit(db, {
      type: 'reconcile_update',
      memberIds: [ownerId],
      resourceType: 'payment_event',
      resourceId: id,
      version: 1,
      payload: { status: createdEvent.status, kind: createdEvent.kind },
    });
  }
  return { created: true, event: createdEvent };
```

- 函数内 `id`、`ownerId` 为既有局部变量。重放（命中 dedup）走 `created:false` 分支不发事件。
- 若 `createPaymentEvent` 本身被包在外部 `db.transaction` 中，事件仍由 event-bus 的事务包装在提交后派发；回滚则丢弃。

## 不需要新 DDL

`docs/v18/CONTRACT.md §1` 的 `family_messages` 新列、`member_chat_reads`、`automation_runs`、`ux_task_handoffs_source` 已足够。event-bus 不改 schema、不建额外表/触发器。
