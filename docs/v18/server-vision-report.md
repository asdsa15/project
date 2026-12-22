# server-vision-report — v1.8 识图升级 / 报告下钻与 SSE / 融合晨间简报 / 多场景摘要

负责代理：`server-vision-report`。范围：方案 §3.2（服务端部分）与 §3.3（识图 auto/receipt、多图、ocr_hint、field_confidence、小票结构化对象）。
未触碰：`routes/ai.ts`、`citations.ts`、`ai-tools.ts`、`actions.ts`、`lib/ai-data.ts`、`schema.sql`、`db/index.ts`、`app.ts`。

## 1. 改动文件

| 文件 | 说明 |
| --- | --- |
| `server/src/lib/recognize.ts` | 新增 `auto`/`receipt` 请求类型、多图消息构造、`ocr_hint` 提示词块、`field_confidence`、小票结构化对象 `receipt` 归一化、近 24h 同额未关联支付事件匹配、共享购物清单待买项模糊匹配 |
| `server/src/routes/recognize.ts` | `POST /api/recognize-image` 新入参校验与兼容；`detected_kind`/`field_confidence`/`receipt` 响应；旧 9 种 kind 响应形状保持不变（仅新增可选字段） |
| `server/src/lib/reports.ts` | `key_numbers` 条目、`finance.categories`/`income_categories`、`anomalies.duplicate_groups`、`large_transactions.items` 携带 `drilldown` 元数据；`anomalies.drilldowns` 聚合疑似重复/大额/预算超支下钻入口；新增 `streamReportForMember()` SSE 引擎（facts → delta* → done / error），复用 `collectReportFacts`/`interpretWithModel`/数字守卫与快照版本化 |
| `server/src/routes/reports.ts` | 新增 `POST /api/reports/generate-stream`（SSE，心跳 `: ping`、鉴权与参数错误在建立流前以普通 400/401 返回，流内异常发 `event: error`） |
| `server/src/lib/briefing.ts` | 新增 `personal_digest`（`buildPersonalDigest` / `collectPersonalDigestContext` / `getStoredPersonalDigest` / `savePersonalDigest`）、`preGeneratePersonalBriefings()`、`startPersonalBriefingSchedule()` / `stopPersonalBriefingSchedule()`；读取简报时挂载 `personal_digest` |
| `server/src/routes/briefings.ts` | `GET /api/briefings/today` 等返回体透传 `personal_digest` |
| `server/src/lib/summarize.ts`（新） | 聊天摘要、行程摘要的上下文采集、LLM 调用、JSON 容错归一化与模板降级 |
| `server/src/routes/summarize.ts`（新） | `registerSummarizeRoutes(app)`：`POST /api/ai/summarize/chat`、`POST /api/ai/summarize/trip/:tripId`（已由 lead 在 `app.ts` 注册） |
| `server/src/index.ts` | 仅新增 `startPersonalBriefingSchedule(app.log)` / `stopPersonalBriefingSchedule()`（与既有 node-cron 接线并列，最小改动） |
| `server/scripts/check-v18-vision-report.mts`（新） | 离线 T18 检查脚本（临时 SQLite + stub LLM，不触碰 `server/data/lifeos.db`） |

未改 `server/src/lib/llm.ts`（沿用既有 `meteredCompletion`/`isLlmConfigured`/cheap profile 与超时降级通路）。

## 2. 接口说明

### 2.1 `POST /api/recognize-image`

```jsonc
// 请求（鉴权同现有）
{
  "kind": "auto",                    // 旧 9 种 + 'auto' | 'receipt'
  "images_base64": ["data:image/jpeg;base64,...", "..."], // 1–3 张；兼容旧 image_base64（images_base64 优先）
  "mime": "image/jpeg",
  "ocr_hint": "端侧预提取文本…"        // 可选，≤20000 字，作为独立文本块注入提示词，不伪装成图片
}
```

- 入参校验：`images_base64` 最多 3 张、每张 `min(16)`；两者都缺失 → `400 invalid_body`；非法 kind → `400 invalid_body`。
- 响应新增可选字段：
  - `kind='auto'`：`detected_kind`（`receipt`/`package`/`exam`/旧 9 种），命中小票时附带 `receipt`，课表/快递等附带既有 `fields` 形状。
  - `field_confidence?: { [field]: 'high' | 'medium' | 'low' }`：模型给出的字段置信度（缺省不编造）。
  - `kind='receipt'`：`receipt` 结构化对象：
    ```jsonc
    {
      "merchant": "永辉超市", "occurred_at": "2026-12-20T10:15:00+08:00",
      "subtotal": 89.5, "discount": 0.7, "paid_amount": 88.8,
      "items": [{ "name": "鲜牛奶", "qty": 2, "unit_price": 12.5, "line_total": 25.0, "is_food": true, "est_shelf_days": 5 }],
      "matched_payment_event_id": "pe-…",   // 近 24h、owner=当前成员、同额、pending 且未关联账单
      "matched_shopping_ids": ["shop-…"]     // 家庭共享 shopping_items 中待买（is_done=0）且名称模糊匹配（归一后相等/包含/bigram Dice≥0.6）
    }
    ```
  - 解析失败/模型返回非 JSON/上游异常：保持现有口径 `502 { error: 'recognize_failed', message }`。
- 旧 9 种 kind 不返回 `receipt`；其既有 `fields`/`warnings`/`model`/`usage` 形状不变。

### 2.2 报告

- `facts.key_numbers` 每项新增 `drilldown: { route, filter, label? }`，例如：
  `{ label: '支出', value: '¥420.50', drilldown: { route: 'transactions', filter: { type: 'expense', from: '2026-12-01', to: '2026-12-31' } } }`。
- `facts.finance.categories[]`：`drilldown: { route:'transactions', filter:{ type:'expense', category:'餐饮', from, to } }`；收入分类 `type:'income'`。
- `facts.anomalies.drilldowns: DrilldownMeta[]`（疑似重复 / 大额支出 / 预算超支）；`duplicate_groups[]` 与 `large_transactions.items[]` 也各带 `drilldown`。
- 注意：`facts.budgets` 结构**保持原样**（不附加 `drilldown`），因为既有 `check-reports.mts` 对预算 items 做 `deepEqual`；预算下钻入口在 `key_numbers` 与 `anomalies.drilldowns` 中提供。历史快照没有 `drilldown` 时不回填。
- `POST /api/reports/generate-stream`，body `{ type:'daily'|'weekly'|'monthly', date?, period?, force?, skip_llm? }`，响应 `text/event-stream`：
  1. `event: facts` → `{ type:'facts', facts, charts, key_numbers_items, anomalies_drilldowns, ... }`（秒出，不等待模型）
  2. `event: delta` × N → `{ type:'delta', section:'overview'|'trends'|'risks'|'suggestions', section_title, text, index }`（逐片文本）
  3. `event: done` → `{ type:'done', snapshotId, created, from_store, status, degraded, degraded_reason, llm_used, llm_model, replacements:[{section,text,reason}], report }`
     - 数字失真/超时/截断/模型不可用：与 `POST /api/reports/generate` 共用同一 `buildStructuredReport` 守卫；`degraded=true`，`done.replacements` 给出最终替换文本（`reason: 'degraded' | 'numbers_rejected' | 'truncated'`），落库快照为降级版本。
     - 同周期已有快照且未传 `force`：`from_store=true`，直接按 facts → delta（最终章节分片）→ done 复用快照，不调用模型。
  4. 流内异常（建流后）：`event: error` → `{ type:'error', code, message }`。心跳每 15s `: ping`，客户端断开即 abort。

### 2.3 简报 `personal_digest`

- `GET /api/briefings/today` 的 `briefing.personal_digest`（未生成时 `null`）：
  ```jsonc
  {
    "brief_date": "2026-12-20", "generated_at": "...", "source": "llm", "model": "…",
    "today_schedule": [{ "title": "提交季度报告", "category": "…", "source": "todo", "date": "2026-12-20" }], // 当日优先 ≤3 项
    "pending_reconcile_count": 4,                         // 仅当前成员、今日、pending 且未关联账单的支付事件
    "upcoming_fixed_costs": [{ "name": "房贷", "amount": 4500, "category": "…", "due_date": "2026-12-20", "days_until": 0 }], // 今日起未来 3 天
    "expiring": { "pantry": ["鲜牛奶"], "medications": ["降压药"], "certificates": ["护照"] }, // 仅当前成员可见：食材/药品本人，证件共享
    "expiring_items": [{ "kind": "pantry", "name": "鲜牛奶", "expiry_date": "…", "days_until": 2, "detail": "…" }],
    "suggestion": "…（≤80 字）", "template_suggestion": "…"
  }
  ```
- 建议生成：cheap profile（`temperature:0.3, maxTokens:400, jsonMode:true, timeoutMs:20000`）返回 `{"suggestion":"…"}`；空/非 JSON/抛错/超时 → 退回 `template_suggestion`（`source:'template'`）；超长截断到 ≤80 字。`skipLlm` 或未配置 LLM 时直接模板。
- 存储：自管理表 `briefing_personal_digests(owner_id, brief_date, digest_json, generated_at, updated_at)`，`CREATE TABLE IF NOT EXISTS` 于 `lib/briefing.ts`，读取 `daily_briefings` 时按 `(owner_id, brief_date)` 挂载；历史/共享简报无记录时为 `null`。**无需修改 `schema.sql`/`db/index.ts`**。
- 定时预生成：`index.ts` 启动 `startPersonalBriefingSchedule(app.log)`（node-cron），按成员设置 `briefing_time`（缺省 `07:15`，东八区 HH:mm）匹配当前分钟，调用与手动生成相同的 `generateDailyBriefing`；当日已有 `status='ok'` 且带 `personal_digest` 的成员直接 `skipped`；单个成员失败只记日志与计数，不向外抛出、不影响其他成员。

### 2.4 多场景摘要

- `POST /api/ai/summarize/chat`，body `{ message_ids?: string[], limit?: number }`（`limit` 钳制 15–200，默认 80；`message_ids` ≤200）：
  - 不传 `message_ids`：取当前成员可见、未删除的 `family_messages` 最近 `limit` 条窗口，再过滤掉本人消息与 `seq ≤ member_chat_reads.last_read_seq` 的已读消息（即最近未读且非本人）；按 seq/created_at 升序。
  - 传 `message_ids`：只取当前成员可见且未删除的那些 id（≤200），忽略已读状态。
  - 响应：`{ summary, action_items:[{ title, due_date?, assignee_name?, source_message_id? }], pending_questions: string[], source:'llm'|'template', message_count, model? }`；空消息不调用模型，返回空结构（`summary:''`、两个数组为空、`message_count:0`、`source:'template'`）。
  - LLM JSON 容错：`source_message_id` 不在本次消息集合的 action item / 无来源的 question 被丢弃；空标题丢弃；`due_date` 的「明天/后天/今天」按东八区归一到 YYYY-MM-DD；非 JSON/抛错/超时退化为模板摘要（结构化三字段始终存在）。
- `POST /api/ai/summarize/trip/:tripId`：按 `isTripVisibleToMember` 校验行程可见（`self` 仅 owner，`family` 家庭成员可见）；汇总该行程关联账单（`transactions.trip_id`）+ 城市/日期轨迹 + `trip_memories` 共同回忆。响应 `{ trip_id, city, summary, highlights: string[], source:'llm'|'template', stats:{ transaction_count, total_expense, top_category, memory_count, day_count }, model? }`。LLM 失败/非 JSON 退模板（保留城市、笔数、总支出 `toFixed(2)`）；不存在 404 `trip_not_found`，无权 403 `forbidden`，未鉴权 401，配额/限流错误原样透传。
- `app.ts` 已由 lead 接入：`await registerSummarizeRoutes(app)`。

## 3. 验证

工作目录 `D:\AI AL\lifeos\server`：

| 命令 | 结果 |
| --- | --- |
| `npx tsc --noEmit` | 通过（exit 0，无输出） |
| `npx tsx scripts/check-v18-vision-report.mts` | **通过 18，失败 0**（见下） |
| `npx tsx scripts/check-reports.mts` | **通过 45，失败 0** |
| `npx tsx scripts/check-briefing-request.mts` | **6/6 passed**（stderr 中 `[briefing] LLM 摘要失败` 为故意断网的降级日志） |
| `npx tsx --test test/fixed-costs-v17.test.ts test/perm-versions.test.ts test/privacy.test.ts test/sharing.test.ts test/v17.test.ts` | **47 pass / 0 fail** |
| `check-briefing.mts` | 未运行：该脚本依赖外网天气/油价/热点源，按要求跳过 |

`check-v18-vision-report.mts` 覆盖（全部离线：临时 SQLite `mkdtempSync` + `DB_PATH`，stub `globalThis.fetch` 只响应 `/chat/completions`，不触碰 `server/data/lifeos.db`）：

1. `kind='receipt'`：receipt 字段完整（merchant/occurred_at/subtotal/discount/paid_amount/items[*].name,qty,unit_price,line_total,is_food,est_shelf_days），匹配近 24h 同额支付事件 `matched_payment_event_id` 与共享购物清单待买项 `matched_shopping_ids`（不匹配已关联/他人/超 24h/金额不符/已完成/已删除项）。
2. `kind='auto'`：根据 mock LLM 返回路由到小票/快递/课表（`detected_kind`）且形状正确。
3. `images_base64`：≤3 张校验（4 张→400）、多图全部作为 image_url 进入请求、兼容旧 `image_base64`、缺失→400。
4. `ocr_hint`：进入提示词独立文本块，未传时不出现。
5. 既有 9 种 kind 兼容；模型返回非 JSON → 502 `recognize_failed`。
6. `generate-stream`：LLM 数字失真时事件严格 `facts → delta… → done`，`done` 带 `snapshotId`/`degraded=true`/`replacements`；替换文本即降级正文；落库快照为降级版本。
7. 同周期无 `force`：`from_store=true`、不再调用模型，事件仍完整；`force` + 合规 LLM：`degraded=false`、`llm_used=true`、新版本快照。
8. 成员隔离：妈妈只统计自己的账单（999+50+7777=8826）；未鉴权 401 / 非法参数 400 / 跨成员快照 404。
9. `drilldown`：`key_numbers` 与 `anomalies.drilldowns` 存在且 route/filter 正确。
10. `buildPersonalDigest`：当日 3 项安排、待核对笔数、未来 3 天固定扣款、临期食材/药品/证件，仅当前成员可见；skipLlm/抛错/非法 JSON/空建议 → 模板；超长建议截断 ≤80 字。
11. `savePersonalDigest` 后 `GET /api/briefings/today` 返回 `personal_digest`；未生成时为 `null`。
12. `preGeneratePersonalBriefings`：按成员 `briefing_time`（东八区）匹配；当日已生成 `skipped`；失败只记录不抛出。
13. `summarize/chat`：默认只取当前成员未读且非本人、未删除的消息；JSON 归一丢弃编造来源/空标题；显式 `message_ids` 只取存在且未删除的；全部已读返回空结构且不调用模型；LLM 非 JSON/抛错 → 模板摘要。
14. `summarize/trip`：家庭成员可见（关联账单 + 共同回忆 + 城市轨迹）；权限（family 可见 / self 仅本人 / 不存在 404 / 未鉴权 401）；LLM 非 JSON 退模板并保留统计。

## 4. 限制与说明

- 小票匹配支付事件的时间窗：`[now-24h, now+5min]`，仅 `owner_id=当前成员`、`status='pending'`、`linked_txn_id IS NULL`、金额相等；匹配只读、不自动关联，具体关联仍由对账接口完成。
- 购物清单匹配按名称归一（去括号/数量/促销词）后相等、包含、或 bigram Dice ≥ 0.6；购物清单为家庭共享，按 `is_done=0 AND deleted_at IS NULL` 取当前可见待买项，未按成员单独过滤（与清单现有家庭共享语义一致）。
- `personal_digest` 的 `today_schedule` 先排当前成员本人当日未完成待办（置顶优先），再补共享家庭事件，合计 ≤3 项；`pending_reconcile_count` 只统计当前成员今日 pending 且未关联账单的支付事件。
- 简报定时预生成按分钟粒度 cron；进程需在目标分钟附近处于运行状态，服务重启后下一次匹配时刻自动继续，不回溯补生成更早时刻的成员（未到时刻前手动访问 `GET /today` 仍会按需生成）。
- 报告 SSE 的 `facts` 立即下发；AI 解读在模型返回后经数字守卫统一校验再分片下发。模型慢时客户端会先收到 `facts` 与心跳；超时口径与非流式 `generate` 一致（模型失败/超时即降级落地，不阻塞 `done`）。
- 历史快照（v1.6/v1.7 已落库）没有 `drilldown` 字段，前端需按可选字段处理，不回填。

## 5. patch-requests

- **无阻塞性 patch 请求**：`app.ts` 与路由注册已由 lead 完成；未改 `schema.sql`/`db/index.ts`/`ai-data.ts`/`routes/ai.ts`。
- 可选（非阻塞）：`briefing_personal_digests` 表目前由 `server/src/lib/briefing.ts` 首访时 `CREATE TABLE IF NOT EXISTS` 自管理，建议后续合入 `schema.sql`/迁移脚本以统一可审计；详见 `docs/v18/patch-requests/server-vision-report.md`。
