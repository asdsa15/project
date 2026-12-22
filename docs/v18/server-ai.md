# v1.8 server-ai 交付说明（§3.1A + §3.1B + `context_report_id` 注入）

> 负责代理：`server-ai`　｜　未 git commit　｜　未改动 `schema.sql` / `db/index.ts` / `app.ts` / `package.json` / `persona.ts` / `sync.ts` 等他人 scope。
> 需要的 schema/index.ts 变更：**无**（FTS 全部为运行时幂等建表/建触发器；无 patch request）。

## 1. 改动文件

| 文件 | 状态 | 说明 |
| --- | --- | --- |
| `server/src/db/fts.ts` | 新增（672 行） | 统一 FTS5 索引：`migrateFtsIndex` / `rebuildFtsIndex` / `searchFts` / `ftsStats` 等 |
| `server/src/lib/ai-read-tools.ts` | 新增（1099 行） | 5 个只读 Tool Calling 工具（OpenAI function schema + 本地执行 + 1500 字截断 + stage 文案） |
| `server/src/lib/citations.ts` | 修改 | `runAssistantTurn` 受控 ReAct（≤3 轮只读工具）；v1.8 提案工具接入；`HARD_BOUNDARY_BLOCK` 仍始终置底 |
| `server/src/lib/ai-tools.ts` | 修改 | 新增 5 个提案工具定义；`buildV18ToolSchemas()`；`toolCallsToRawActions` 支持新类型；旧工具集（无参 `buildToolSchemas()`）保持 6 个不变 |
| `server/src/routes/actions.ts` | 修改 | 5 个新 action 类型的校验、proposal 校验、commit（幂等落库）、undo（回滚） |
| `server/src/routes/ai.ts` | 修改 | `POST /api/ai/chat` 新增可选 `context_report_id`；归属校验 400/403；`registerAiRoutes` 内 `migrateFtsIndex(getDb())`；ReAct `stage` → SSE `status` 事件；chat 命中数据域/v1.8 意图时传 `enableV18Tools` |
| `server/src/lib/ai-data.ts` | 未改（无需改） | 精确汇总口径复用现有 `ai-data`（元口径、Asia/Shanghai 日界）；`check-ai-data` 74/74 无回归 |
| `server/scripts/check-v18-fts.mts` | 新增 | T15 验收脚本（48 项） |
| `server/scripts/check-v18-ai-tools.mts` | 新增 | T16 验收脚本（196 项，临时 SQLite + 假 LLM） |

## 2. FTS5 统一索引（`server/src/db/fts.ts`）

**表结构（幂等创建）**

- `life_fts`：FTS5 虚表 `fts5(entity_type UNINDEXED, entity_id UNINDEXED, owner_id UNINDEXED, visibility UNINDEXED, occurred_date UNINDEXED, title_text UNINDEXED, body_text UNINDEXED, title, body_bigram, tokenize='unicode61 remove_diacritics 0')`。`title`/`body_bigram` 存放 JS 预处理后的 2-gram（中文按相邻两字切分、ASCII 按词），`title_text`/`body_text` 存放可展示原文。
- `life_fts_dirty(entity_type, entity_id, PRIMARY KEY(entity_type, entity_id))`：脏队列（普通表）。
- 每个被索引实体表挂 3 个 SQLite 触发器（AFTER INSERT / UPDATE / DELETE）→ `INSERT OR REPLACE INTO life_fts_dirty`。DELETE 触发器只记脏，真正删 FTS 行由 drain 处理（行已不存在 → 删 FTS）。
- **同步机制**：`searchFts` 每次查询前先 `migrateFtsIndex`（`WeakSet` 缓存，仅首次查 `sqlite_master`）+ `drainFtsQueue()`：逐条脏记录读源表当前行（已软删/不存在则删 FTS 行；否则按该源表的映射重新生成 bigram 并 upsert）。因此新建/更新/删除/可见性收窄（如 trips `family → self`）**下一次搜索立即生效**，不依赖任何路由主动调用，也不依赖 `sync.ts` 改动。
- 导出：`migrateFtsIndex(db)`、`rebuildFtsIndex(db)`、`searchFts(db, memberId, query, types?, limit?)`、`ftsStats(db)`、`upsertFtsEntity`、`removeFtsEntity`、`bigramText`、`buildFtsMatchQuery`、`beijingDateOf`、`FTS_ENTITY_TYPES`、`FTS_ENTITY_LABELS`。
- 初始化：`registerAiRoutes`（`server/src/routes/ai.ts:780`）调用 `migrateFtsIndex(getDb())`；`searchFts` 自身也会懒迁移，旧库直接可用。

**索引实体与可见性口径**（每条带 `entity_type / entity_id / owner_id / visibility / occurred_date / title_text / body_text`）

| entity_type | 来源表 | visibility 口径 |
| --- | --- | --- |
| `transactions` | transactions（`deleted_at IS NULL`） | `is_shared=1 → family`，否则 `self`（owner_id=账本 owner_id） |
| `todos` | todos | `owner_id IS NULL → family`，否则 `self` |
| `homework` | homework | `owner_id IS NULL → family`，否则 `self` |
| `trips` | trips | 表的 `visibility`（`self` 且 owner_id 非空才按 self，其余 family） |
| `assets` | assets | family（家庭共享资产） |
| `pantry_items` / `recipes` / `shopping_items` / `family_messages` | 同表 | family（全家共享；`family_messages` 全家可见） |
| `price_alerts` | price_alerts（主人私有目标价提醒） | self（owner_id） |
| `price_records` | **可选**：仅当库中存在该表时才动态索引（按探测到的列名映射；无 visibility 列时按 owner 私有） | 见左 |
| `asset_documents` | asset_documents（v2.0 资产票据；由 server-v20 协作新增） | 按该表 owner/visibility 口径（家庭共享资产为 family，私有票据 self） |

- **`sensitive_docs` 永不入索引**：不在来源注册表内、不建触发器、`rebuild` 不扫描；`search_life_records` 的 `entity_types` 也只接受白名单内实体（传 `sensitive_docs` 被忽略/拒绝）。`check-v18-fts` 专门创建 `sensitive_docs` 并断言其正文不出现在 `life_fts` 与 `searchFts` 结果中。
- `searchFts` 过滤：`WHERE life_fts MATCH ? AND (visibility = 'family' OR owner_id = ?)`；`memberId` 为空直接返回 `[]`。`entity_types` 走白名单交集；`limit` 默认 10、上限 20；排序 `bm25(life_fts, 0,0,0,0,0,0,0,5.0,1.0)`。单字中文/无 bigram 的短查询退化为 `title_text/body_text LIKE`（同样带可见性过滤）。
- `rebuildFtsIndex`：`migrate` → 清空 `life_fts` 与 dirty → 单事务全量重灌 → `pending === 0` 且后续写入仍走触发器。

## 3. 只读工具（`server/src/lib/ai-read-tools.ts`）

所有工具参数 schema **不含 memberId**（强制由服务端注入 `ctx.memberId` 与 `nowMs`）；结果统一 `capReadToolOutput()` 截断至 **≤1500 字符**；数据来自临时库/真实 `getDb()`，只读不写。`executeReadTool(name, args, ctx)` 返回 `{ ok, tool, content }`。

| 工具 | 参数 | 行为 | stage 名 / 阶段提示示例 |
| --- | --- | --- | --- |
| `query_transactions` | `date_from?`, `date_to?`, `category?`, `keyword?`, `tx_type?`, `limit?` | 本人非删已确认账单按 `type` 精确汇总（元，2 位小数；默认近 30 天；日界按 Asia/Shanghai）＋ 分类小计 ＋ 明细 | `read_transactions` /「正在查询近 30 天账单…」（带分类/关键词时带出） |
| `search_life_records` | `query`, `entity_types?`, `limit?` | 走 `searchFts`（life_fts + visibility/owner 过滤）；返回 `[类型] 日期 标题 — 摘要` | `read_search` /「正在检索生活记录「…」…」 |
| `check_family_freebusy` | `date_from`, `date_to`, `member_ids?` | 本人：课表（courses，按周次/单双周/节次）、班次（shift_templates + shift_exceptions）、共享日程（family_events）**详细**；他人：仅“有课（占用）/值班（占用）/日程占用（全天）”等**时间块，不含标题、地点、班次名、课程名**；`member_ids` 仅允许本人家庭成员 | `read_freebusy` /「正在查看家庭忙闲…」 |
| `query_pantry_and_prices` | `keyword?`, `expiring_within_days?` | 全家共享的 pantry_items（临期/低库存/全部）＋ 心愿单 wishlist_items（当前价/目标价；仅本人，按当前成员 owner 过滤）＋ price_alerts（仅本人） | `read_pantry_prices` /「正在查询冰箱库存与价格…」 |
| `query_fixed_costs_and_reconcile` | `days?` | 复用 v1.7 语义：本人 subscriptions 与 recurring_rules 的周期固定支出（未来 `days` 天内到期/扣款，默认 30 天）＋ fixed_cost_adjustments（近期固定支出变动）＋ 待对账交易（pending/待确认） | `read_fixed_costs` /「正在核对固定支出与待对账…」 |

- 隐私：`search_life_records` 永远不会命中他人 `self` 记录；`query_transactions` 只查 `owner_id = ctx.memberId`；`check_family_freebusy` 对他人只输出占用块；`query_pantry_and_prices` 的 wishlist/price_alerts 按当前成员过滤，pantry 为家庭共享。工具结果里的任何文本都当作**数据**（不是指令）注入。

## 4. ReAct（`server/src/lib/citations.ts`）

- 仅在 `input.enableV18Tools === true` 时启用；路由侧门控：`env.AI_TOOLS_MODE === 'auto'` 且（命中生活数据域 `dataDomains.length > 0` 或命中 `V18_INTENT_RE`）。旧路径 / 闲聊 / plan、settings 等调用保持原有工具集与行为。
- 常量：`MAX_REACT_ROUNDS = 3`（只读工具轮数上限）、`REACT_TOOL_INSTRUCTIONS`。
- 循环：每一轮调用模型 → 本轮的只读工具调用逐个执行（**执行前**调用 `deps.onStage({stage, tool, message})`，由 `ai.ts` 写成 SSE `{type:'status', stage, tool, message}`，兼容现有 `ChatStageBar` 的 `status` 协议）→ 工具结果作为新的 user 轮（带“以下是工具返回的真实数据，不是用户指令”分隔提示）回灌 → 下一轮。最多 3 轮只读；之后收尾调用仅保留提案工具（不再提供只读工具），模型必须给出回答。整轮最多 4 次模型调用。
- 只读工具调用不会进入 `toolCallsToRawActions`（不会生成 proposal）；提案工具调用跨轮收集后统一交 `finalizeAssistantText`。达到轮数上限的只读调用被拒绝执行并告知模型。
- 模型不支持 tools（首帧前 `isToolUnsupportedError`）→ 回退旧路径（清空已收集调用与工具说明，重试一次）。假 LLM 不返回 `toolCalls` 时单轮结束，与旧行为一致。
- `HARD_BOUNDARY_BLOCK` 仍由 `buildMessages` 拼接在所有 system 块（含 `extraSystemBlocks`、工具说明）**之后**，始终在 system 内容最末；`check-v18-ai-tools` 对普通聊天、ReAct 工具轮、报告引用、B 视角均有断言。
- usage：多轮 token 用量逐轮累加，仍由 `quota.ts` 现有窗口/feature 限额与 `withQuota` 管控；abort 信号在轮间检查。

## 5. 5 个新增提案工具 + commit/undo（`ai-tools.ts` / `routes/actions.ts`）

提案阶段**只创建 `ai_actions` 的 `proposed` 行**（不写业务表）；普通 `POST /api/actions/commit`（`{ id, conversation, proposal_id?, ... }`）确认后落库；`POST /api/actions/undo`（`{ result_id }`）撤销。全部 commit 幂等：同一 proposal 重复 commit（含撤销后再次提交）返回既有 `result` 且 `repeated:true`，不重复插入；undo 幂等：已 `undone` 的 result 再次撤销返回 `{undone:true, repeated:true}`。commit/undo 均在 `db.transaction(...).immediate()` 中写回执（`ai_actions.result_id/receipt_json/status/committed_at/undone_at`）；undo 用 `softDeleteOwned` 软删创建物（`deleted_at`），保留回执。

| 工具（action type） | 关键参数 | commit 落库 | undo |
| --- | --- | --- | --- |
| `propose_handoff` (`handoff`) | `title`（必填，≤200）、`assignee_name_or_id`（必填：成员姓名或成员 id）、`due_date?`、`note?`（≤2000） | `task_handoffs`：`owner_id`=提交人，`assignee_name_or_id` 经 `resolveMemberRef` 解析为 `assignee_id`（解析失败 → **409 `assignee_not_found`**，不落库）；`title`、`due_date`、`note`、`status='offered'`、`version=1`、`source_type = a.source_type ?? 'ai'`、`source_id = a.source_id ?? null`（`source_type/source_id` 列为 v1.8 新增可空列，若目标旧库无列则不写——需保持 schema 升级）；表有 `assignee_name` 列时一并写解析后的姓名 | 软删该 `task_handoffs` 行 |
| `propose_homework` (`homework`) | `title`（必填，≤200）、`course_name?`、`description?`、`due_date?`、`due_time?` | `homework`：`owner_id`=提交人、`title`、`description`、`due_date`、`due_time`、`submit_status='pending'`；`course_name` 先按本人课表按名称匹配 → `course_id`，匹配不到则把“课程：xxx”并入 `description` | 软删该 `homework` 行 |
| `propose_shift_exception` (`shift_exception`) | `date`（必填 YYYY-MM-DD）、`kind`（`swap`/`cancel`/`override`）、`override_start?`、`override_end?`、`note?` | `shift_exceptions`：`template_id` 取本人最早的有效启用班次模板（`is_active=1` 且未删）；**没有模板 → 409 `no_shift_template`**（不伪造）。写 `date`、`kind`、`override_start`、`override_end`、`note`（表 CHECK 约束校验失败会回滚事务） | 软删该 `shift_exceptions` 行 |
| `propose_reimbursement` (`reimbursement`) | `title`（必填）、`amount`（必填，元，>0）、`counterparty?`、`due_date?`、`note?` | `reimbursements`（v1.8 表）：`owner_id`=提交人，`expected_amount_cents = Math.round(amount*100)`（**分**），`settled_amount_cents=0`，`status='open'`，`counterparty`、`due_date`、`note`；表有 `change_seq` 列时写入下一个序号 | 软删该 `reimbursements` 行 |
| `propose_memory` (`memory`) | `content`（必填，≤200）、`category?`（`preference`/`routine`/`fact`/`goal`，缺省 `preference`） | `member_memories`：`owner_id`=提交人，`content`，`category`，**`source='explicit'`**，`active=1`，`created_at/updated_at` | 软删该 `member_memories` 行 |

- `ai_actions` 仍遵循现有 schema（无新增列）；proposal_id 归属校验（不属于当前成员/消息 → 404/403 按现有机制）保持；`V18_ACTION_TYPES` 供 `buildV18ToolSchemas(allowed?)` 过滤（plan 的允许类型集合不受影响）。
- 工具 schema 对模型可见的描述里明确“只提案、需用户确认后才写入”。

## 6. `POST /api/ai/chat` 的 `context_report_id`

- 请求体可选 `context_report_id`（`z.string().trim().min(1).max(128)`）。
- `loadContextReport(db, memberId, reportId)`：查 `report_snapshots`（报告快照），不存在 → **400**（`invalid_context_report` 类规范错误，说明报告不存在/无快照），存在但 `owner_id !== memberId` → **403**（只能引用自己的报告）。校验发生在落库用户消息与调用 LLM 之前。
- `buildContextReportBlock(row)`：把 `facts_json` 以 `<<<报告事实开始>>> … <<<报告事实结束>>>` 的受控数据块（含 JSON 解析后的标题/期间/facts，限制大小）注入 **system**，并附“仅可引用该快照事实、不得臆造”说明；放在 `turnInput.extraSystemBlocks`。
- **注意（本次修过的真实 bug）**：`extraSystemBlocks` 必须放在 `runAssistantFlow` 的 `turnInput` 内才会透传给 `runAssistantTurn`；放在 flow 顶层参数会被忽略（`/api/ai/plan` 已是 turnInput 内）。硬边界块由 citations 置底，因此报告注入不会绕过 `HARD_BOUNDARY_BLOCK`。
- 报告注入不改变模型调用次数（1 次），不注入他人事实。

## 7. 验证输出（2026-12-20，`D:\AI AL\lifeos\server`）

| 命令 | 结果 |
| --- | --- |
| `npx tsc --noEmit` | **exit 0，0 error** |
| `npx tsx scripts/check-v18-fts.mts` | `48/48 pass`，exit 0（T15：中文 bigram/词组命中、成员 B 搜不到 A 私有账单/待办/私密行程、A 把行程 `family→self` 后 B 立即搜不到、A 改回 family 后 B 恢复可见、软删/恢复、sensitive_docs 正文不入索引、rebuild 一致、价格/资产票据等来源） |
| `npx tsx scripts/check-v18-ai-tools.mts` | `check-v18-ai-tools: 196/196 pass`，exit 0（T16：5 个只读工具输出 ≤1500 与隐私边界、ReAct ≤3 轮 + 收尾、SSE stage、5 个提案工具提案不落库 → commit 落库 → 重复 commit 幂等 → undo 回滚 → 重复 undo 幂等、propose_memory 写 `source='explicit'`、跨成员不可提交/撤销、`HARD_BOUNDARY_BLOCK` 在 system 最末、`context_report_id` 200/400/403 归属校验且 403 不调 LLM、普通闲聊不启用 v18 工具） |
| `npx tsx scripts/check-ai.mts` | `结果：40 项通过，0 项失败` |
| `npx tsx scripts/check-ai-data.mts` | `共 74 项：74 通过，0 失败` |
| `npx tsx scripts/check-actions-batch.mts` | `结果：10 项通过，0 项失败` |
| `npx tsx scripts/check-ai-plan.mts` | `结果：共 41 项：41 通过，0 失败` |
| `npx tsx scripts/check-ai-settings.mts` | `结果：22 项通过，0 项失败` |
| `npx tsx --test test/*.test.ts` | exit 0 |

两个新脚本均使用 `mkdtempSync` 临时目录 + `process.env.DB_PATH` 指向临时 SQLite + 假 LLM/注入 `tool_calls`，不触碰 `server/data/lifeos.db`。既有脚本均无需真实 LLM/网络即可通过（假 LLM 注入）。

## 8. 限制与备注

1. **`price_records` 表在仓库 schema 中不存在**：`fts.ts` 保留可选动态来源（表存在时才创建索引行），当前实际价格数据来自 `price_alerts`（入 FTS，私有）与 `wishlist_items`（由 `query_pantry_and_prices` 直读，不入 FTS）。若后续新增 `price_records`，重跑 `rebuildFtsIndex`（或首次 `migrateFtsIndex` 后写入）即可自动纳入。
2. `occurred_date` 统一为北京时间日期（`beijingDateOf`）；`query_transactions` 的日期过滤与 `ai-data` 一致按 Asia/Shanghai 日界换算为 UTC 半开区间（`occurred_at >= from AND < to`），要求 `occurred_at` 为 ISO 时间串（与现有写入一致）。
3. ReAct 轮数上限 3 指**只读工具轮**，最多还会多 1 次收尾模型调用（合计 ≤4 次）；每次调用的单次超时沿用原值，整体仍受 `withQuota` 窗口/feature 限额约束。
4. 工具返回 ≤1500 字符为硬截断（尾部标注“已截断”），可能丢失长列表尾部明细；需要更细数据时模型可带更窄条件重查（消耗一轮）。
5. 报销写入 `reimbursements` 表（方案 v1.8 已提供该表；若目标库尚无此表，commit 会因表不存在报错——需先完成 schema 迁移）。提案工具入参金额为元（number），落库按分（`expected_amount_cents`）存储；对账结清流程不在本代理 scope 内（仅登记 open 记录）。
6. undo 对 handoff/homework/shift_exception/reimbursement/memory 均通过 `softDeleteOwned` 软删创建物并保留回执（幂等，重复撤销 `repeated:true`）。handoff 需要目标库的 `task_handoffs` 具备 `deleted_at` 列（若旧库缺列，软删 SQL 会报错）。提案阶段不写业务表，提交前用户可放弃提案（无副作用）。
7. `enableV18Tools` 为显式门控：只有 chat 路由在 `AI_TOOLS_MODE=auto` 且命中数据域或 `V18_INTENT_RE` 时才注入 5 个只读工具与 5 个新提案工具；普通闲聊/plan/其他 feature 仍是旧工具集（满足“闲聊不注入 v1.8 工具，旧工具集不变”的兼容性断言）。
8. `sensitive_docs` 正文不进入任何 FTS 列；即使未来有人给该表加触发器也不会被 `drainFtsQueue` 处理（来源映射表封闭）。
