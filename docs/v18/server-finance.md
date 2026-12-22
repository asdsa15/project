# server-finance — v1.9 财务/采购闭环服务端交付说明

范围：方案 §4.3 闭环 1（小票一拍四联）/ 闭环 3（垫付→报销→核销→退款统一口径）、§6 T19/T21、§7 Batch 6。

## 0. 变更文件

新增（自包含，未改 `schema.sql` / `db/index.ts` / `app.ts` / `package.json`）：

| 文件 | 说明 |
|---|---|
| `server/src/modules/v19/receipt-commit.ts` | 小票归一化、hash、幂等持久化、四步执行（`commitReceipt` / `getReceiptCommit` / `ensureV19FinanceTables`） |
| `server/src/modules/v19/reimburse.ts` | 报销/结算/核销/退款纯函数 + SQL（`reimbursementEffect`、`personalConsumptionOfTxn`、`computePeriodFinance`、`loadOwnerReimbLedger`、`summarizeReceivables`、`resolveRefundCategory` + CRUD/settle/writeOff） |
| `server/src/routes/v19-finance.ts` | `registerV19FinanceRoutes(app)`，全部 v1.9 财务路由（沿用现有 `X-API-Key` → `req.member` 鉴权与 `{error:{code,message}}` 错误格式） |
| `server/scripts/check-v19-receipt.mts` | T19 检查（71 项） |
| `server/scripts/check-v19-reimburse.mts` | T21 检查（115 项） |

修改（保留 server-vision-report / server-ai 全部既有改动）：

| 文件 | 改动 |
|---|---|
| `server/src/lib/reports.ts` | `queryTypeTotals/queryCategories/collectBudgetFacts/collectReportFacts/getReportTrendsForMember` 改为复用 `computePeriodFinance`；`ReportFacts.finance` 增加 `refund_total/reimbursed_offset/written_off_added`；新增 `ReportFacts.receivables`；趋势桶增加 `refund/reimbursed_offset/written_off_added/refund_total` 与 `totals.net`，`view=cash` 走现金流视角；`drilldown`/`generate-stream` 既有行为不变 |
| `server/src/lib/ai-data.ts` | 月总结/分类统计改走 `computePeriodFinance`，新增「应收｜待报销应收」独立行（不计入支出/收入） |
| `server/src/modules/v17/reconcile.ts` | `/api/reconcile/today` 追加 v1.9 财务摘要字段（见 §4.4） |
| `server/test/v17.test.ts` | 仅同步 reconcile 响应的精确结构断言（两处，见 §5） |

`app.ts` 注册、新表 DDL 建议见 `docs/v18/patch-requests/server-finance.md`。

---

## 1. 小票一拍四联 `POST /api/receipts/commit`

### 1.1 请求体（宽容解析；金额单位一律「元」，与 `transactions.amount` 一致）

```jsonc
{
  "receipt_id": "可选幂等键",            // 必填，trim 后 1..200 字符
  "merchant": "盒马",                    // 可选 ≤120
  "occurred_at": "2026-12-20T10:30:00+08:00", // 可选，缺省=当前时间
  "paid_amount": 47,                     // 实付，元，>0 且 ≤1e8（首次必填；重试/幂等重提可省略）
  "subtotal": 52, "discount": 5,         // 可选，元；仅用于校验提示，不改变入账额（入账=paid_amount）
  "matched_payment_event_id": "pe-...",  // 可选
  "matched_shopping_ids": ["shop-1"],    // 可选
  "receipt_url": "...", "note": "...", "category": "餐饮", // 可选（category 为额外宽容字段）
  "steps": ["transaction"],              // 可选；缺省/空数组=全部四步
  "items": [{
    "name": "牛奶", "qty": 2, "unit": "盒",
    "unit_price": 12, "line_total": 24,  // 元
    "is_food": true,                     // 缺省 true
    "est_shelf_days": 7,                 // 缺省 3（DEFAULT_SHELF_DAYS），夹在 0..3650
    "selected": true,                    // 缺省 true
    "save_pantry": true,                 // 缺省 = is_food
    "record_price": true,                // 缺省 = 有 unit_price 或 line_total
    "price_note": "...", "discount_allocated": false, "category": "乳品"
  }]
}
```

归一化规则（`normalizeReceiptPayload`）：

- 金额宽容：number 或字符串（去 `¥ ￥ , ， 空格 元`）→ 四舍五入到分。`paid_amount` 必填正数（首次缺 → `400 invalid_amount`）。
- 布尔宽容：`true/1/yes/on` ↔ `false/0/no/off/''`。
- `occurred_at`：ISO 字符串；`YYYY-MM-DD` 按北京时间 12:00；无时区 `YYYY-MM-DD HH:mm[:ss]` 按 +08:00；统一存 UTC ISO。缺省=now。
- 条目：非对象/空名条目被忽略；`qty` 缺省 `'1'`（数字或字符串）；`unit_price>0` 才有效，`line_total≥0`；`items` 最多 200 条。
- `matched_shopping_ids`：字符串数组，去空去重，最多 200，排序后入库。
- `steps`：仅 `transaction | shopping | pantry | prices`，去重保序；非法值 → `400 invalid_steps`。
- `price_note` ≤200；`name` ≤120；`note` ≤500；`receipt_url` ≤1000。

### 1.2 幂等与冲突

- 持久化表 `receipt_commits(receipt_id PK, owner_id, payload_json, payload_hash, result_json, created_at, updated_at)`（`ensureV19FinanceTables` 在模块内 `CREATE TABLE IF NOT EXISTS` 保底）。
- `payload_hash` = 关键载荷的 canonical JSON + sha256：merchant, occurred_at, subtotal, discount, paid_amount_cents, items[全部归一化字段], matched_payment_event_id, matched_shopping_ids(排序), receipt_url, note, category。**`steps` 不入 hash**（重试可带不同 steps）。
- 同一 `receipt_id`：
  - 不同 owner → `409 receipt_conflict`（不泄露存在性内容）；
  - 带业务字段重提且关键载荷不一致 → `409 receipt_conflict`；
  - 不带业务字段（或只带 `receipt_id`/`steps`）→ 直接返回已存回执（`idempotent:true`）。
- 幂等粒度：每一步成功后写入 `result_json.steps[step]`，再次提交时已 `ok===true` 的步骤**不再执行**；只有失败/未执行的步骤（或 `steps` 显式指定的未完成步骤）会重跑。`steps:['prices']` 只重试 prices。
- 缺省 `matched_payment_event_id` 校验：事件属于当前成员、未删（否则 `404 payment_event_not_found`）；`ignored` → `409 payment_event_ignored`；kind 非 `payment/auto_debit` 或收入方向 → `400 invalid_payment_event`；金额已知且 ≠ 实付分 → `400 payment_event_amount_mismatch`；已 resolved 但无有效支出交易 → `409 payment_event_unavailable`。

### 1.3 四步行为（每步独立事务；单步失败只记该步 `failed`，不影响其它步骤）

**① transaction（防重记账）** — 按顺序：

1. 显式 `matched_payment_event_id` → `linkReceiptToPaymentEvent`：
   - 事件已 `resolved` 且有有效支出交易（金额=实付）→ 只补小票备注/附件，`action:'linked'`，`duplicate:true`；
   - 事件 `pending/recorded`：若已存在同额同北京自然日的本人已确认支出交易 → 事件置 `resolved` 并 `linked_txn_id` 指向它；否则调用现有 `resolvePaymentEvent(db, {id:ownerId}, eventId, {amount_cents: paidCents})` 生成**唯一**一笔交易（dedup `pe-txn:<eventId>`），再回填 counterparty 并补小票备注；`action:'created'` 或 `'linked'`，`payment_event_resolved:true`。
2. 未显式指定：自动匹配同成员、未删、`status IN ('pending','recorded')`、`kind IN ('payment','auto_debit')`、非收入方向、`amount_cents = 实付分`、且 `occurred_at` 的**北京自然日 = 小票北京日**的支付事件 → 走同上逻辑（`linked_reason:'auto_event_*'`）。
3. 无支付事件：若已有同成员、同额（元，2 位内相等）、同北京自然日、未删、`type='expense'`、`kind IN ('payment','auto_debit')`、`confirm_status='confirmed'` 的交易 → 只关联备注/附件，`action:'linked'`，`duplicate:true`，`linked_reason:'existing_txn'`。
4. 否则新建 1 笔：`id=randomUUID`, `amount=paid_amount`（元）, `type='expense'`, `category=category ?? '其他'`, `source='manual'`, `kind='payment'`, `confirm_status='confirmed'`, `dedup_hash='receipt-txn:<receipt_id>'`, `counterparty=merchant`, `occurred_at`, note=`【小票:<merchant|未命名商户> <receipt_id>】 … [小计/优惠/实付] [附件]`。`action:'created'`，`created:true`。dedup_hash 冲突时回查既有交易 → `linked`。

备注/附件标记 `【小票:<商户> <receipt_id>】`，幂等追加不重复。

**② shopping（消购物清单）**：对 `matched_shopping_ids` 中本人未删的 `shopping_items` 置 `is_done=1`、`claimed_by=COALESCE(claimed_by, ownerId)`、`updated_at=now`（表无 `purchased/bought_at`，以 `is_done` 为准）；已 `is_done=1` 的记 `already_done_ids`；不存在/已删/非本人的记 `missing_ids`（不报错）。不暴露任何支付凭证字段给购物清单。不修改家庭其他成员的私有清单条目。

**③ pantry（入冰箱库存）**：`is_food && save_pantry && selected` 的条目写入 `pantry_items(id, owner_id, name, qty, category, expiry_date, note, created_at, updated_at)`；`expiry_date = occurred_at 的北京日期 + est_shelf_days 天`（缺省 3 天，`YYYY-MM-DD`）；`note` 含 `receipt_id`+条目键用于去重；同 owner 未删同名同 note 已存在 → `skipped_existing`。`qty` 为文本。

**④ prices（记商品价格）**：`record_price` 且有明确单价（`unit_price` 优先，其次 `line_total` 折算；元）的条目写入 `price_records(id, owner_id, item_name, price, unit, qty, store, recorded_at, price_note, source='receipt', receipt_id, receipt_item_key, txn_id, created_at, updated_at, deleted_at, change_seq)`；`recorded_at = occurred_at`；`txn_id` 取自已完成的 transaction 步骤结果（若已建/已关联）。**整单优惠未分摊规则**：`discount>0` 且条目 `discount_allocated` 不为真 → `price_note = '含整单优惠参考价'`（覆盖条目自带 price_note 以保证不污染纯历史单价）；`discount=0` 或无 discount → 用条目 `price_note`。按 `(owner, receipt_id, receipt_item_key)` 去重，重试不翻倍。

表 `price_records` 不在现有 schema 中：`ensureV19FinanceTables` 会尝试 `CREATE TABLE IF NOT EXISTS price_records(...)`（另导出 `PRICE_RECORDS_DDL`）；若该表被只读/不可写导致创建或写入失败 → 仅 prices 步骤 `failed`，其它步骤照常提交，后续 `steps:['prices']` 可重试。缺表时 FTS 索引可选读到即用、不报错。

### 1.4 响应

`POST /api/receipts/commit` → 200：

```jsonc
{
  "receipt_id": "r-1",
  "ok": true,                    // 四步全部 ok
  "status": "completed",         // completed | partial
  "requested_steps": ["transaction","shopping","pantry","prices"],
  "completed_steps": [...], "pending_steps": [],
  "idempotent": false,           // 本次是否未执行任何步骤
  "payload_hash": "…", "created_at": "…", "updated_at": "…",
  "warnings": [...],             // subtotal-discount≠paid、line_total 合计≠subtotal 等提示
  "transaction": { "ok":true, "action":"created|linked|skipped|failed", "status":"…", "count":1, "ids":["txn-id"],
                   "id":"txn-id", "transaction_id":"txn-id", "amount":47, "paid_amount":47,
                   "created":true, "linked":false, "duplicate":false,
                   "payment_event_id":null, "linked_reason":"created_txn", "payment_event_resolved":false,
                   "error": { "code":"…", "message":"…" } },   // 仅 failed 时
  "shopping": { "ok":true, "action":"…", "count":1, "ids":["shop-1"], "marked":1, "requested_ids":[...], "already_done_ids":[], "missing_ids":[] },
  "pantry":   { "ok":true, "action":"…", "count":2, "ids":[...], "added":2, "skipped_existing":0, "skipped_not_selected":0 },
  "prices":   { "ok":true, "action":"…", "count":3, "ids":[...], "recorded":3, "skipped_no_price":0 },
  "steps": { "transaction": {...}, "shopping": {...}, "pantry": {...}, "prices": {...} }
}
```

- 未请求且从未执行的步骤以 `action:'skipped'`、`ok:true` 的占位返回（不计入 `pending_steps` 判定之外的完成）。
- `ok = pending_steps.length === 0`（四步全部完成）。
- `GET /api/receipts/commits/:receipt_id` → 同结构回执（`idempotent:true`，`requested_steps`=全部）；非本人/不存在/缺表 → `404 receipt_not_found`。

### 1.5 错误码一览

`400 invalid_receipt_id | invalid_body | invalid_items | invalid_amount | invalid_steps | invalid_occurred_at | invalid_payment_event | payment_event_amount_mismatch`；`404 payment_event_not_found | receipt_not_found`；`409 receipt_conflict | payment_event_ignored | payment_event_unavailable`；步骤内失败由 `step_failed` 或 HttpError code 体现于 `steps.<step>.error.code`。

---

## 2. 报销 / 垫付 / 退款 API

全部要求 `X-API-Key` → `req.member`；**非 owner 的 id 一律 404**（`404 reimbursement_not_found`，不泄露存在性）。

| 方法 & 路径 | 说明 |
|---|---|
| `GET /api/reimbursements?status=open\|partial\|settled\|written_off\|all&include_deleted=true\|false\|1\|0` | 仅当前成员；默认 `status=all`、`include_deleted=false`。`open` 过滤 `status IN ('open','partial')`（未结清）；其余精确匹配；非法 `status`/`include_deleted` → `400 invalid_query`。默认排除软删。`created_at DESC, id DESC`。返回 `{items, count, summary:{all,open,partial,settled,written_off,outstanding,receivable_total_cents,receivable_total}, receivables}` |
| `POST /api/reimbursements` | 201；body `{title, expected_amount_cents, source_txn_id?, counterparty?, due_date?, note?, attachment_url?}` |
| `GET /api/reimbursements/:id` | 视图 |
| `PATCH /api/reimbursements/:id` | 局部更新 |
| `DELETE /api/reimbursements/:id` | 软删 |
| `POST /api/reimbursements/:id/settle` | body `{amount_cents, txn_id?, settled_at?}` → `{...view, settlement}` |
| `POST /api/reimbursements/:id/write-off` | body `{}` 或 `{amount_cents?}`（必须=当前剩余）→ `{...view, idempotent}` |

**视图 `ReimbursementView`**：`id, title, counterparty, due_date, note, attachment_url, source_txn_id, expected_amount_cents, settled_amount_cents, written_off_cents, remaining_cents, status, expected_amount, settled_amount, written_off_amount, remaining_amount（元）, created_at, updated_at, deleted_at, change_seq, settlements:[{id, reimbursement_id, txn_id, amount_cents, amount, settled_at}], source_txn:{id, amount, type, category, kind, note, counterparty, occurred_at, confirm_status, deleted_at} | null`。

**金额单位**：报销一切金额字段为**分**（整数，元字段为派生展示）。上限 `1e11` 分（10 亿元）。

### 2.1 字段校验

- `title` 必填非空 ≤200；`counterparty` ≤120；`note` ≤2000；`attachment_url` ≤2000，须 `http(s)://` 或 `/` 开头；`due_date` 可选 `YYYY-MM-DD` 且须真实日期（`400 invalid_due_date`）；可选字段传 `null`/`''` 清空。
- `expected_amount_cents` 必填正整数分（数字或整数字符串）；0/负数/小数/超限 → `400 invalid_amount`。
- `source_txn_id`：给了须为当前成员未删交易，否则 `404 source_txn_not_found`；不限制交易方向/类型。
- `id`：trim 后非空且 ≤128，否则 `400 invalid_id`。路径参数超过 Fastify 默认 `maxParamLength=100` 时由框架在 handler 之前返回 `414 FST_ERR_MAX_PARAM_LENGTH`。

### 2.2 PATCH 规则

- `title/counterparty/due_date/note/attachment_url`：任意未删状态可改。
- `expected_amount_cents`：仅当报销单**尚无任何结算** 且状态为 `open` 时允许改（且新值 ≠ 旧值）；一旦发生结算或核销 → `409 reimbursement_locked`。传相同值视为无变化。`written_off` 单不可改预计金额；不可改 `owner_id/source_txn_id/status/settled_amount_cents`。空 body `{}` 返回当前视图。

### 2.3 DELETE（软删）

- 存在结算记录（或 `settled_amount_cents>0`）→ `409 reimbursement_has_settlements`（提示改用核销；不级联删结算、不改交易）。
- 否则写 `deleted_at/updated_at/change_seq+1`，返回 `{ok:true, id, deleted_at}`；重复删除本人已软删单 → `200 {ok:true, id, deleted_at, already_deleted:true}`。
- 软删后不计入应收与任何口径（源交易恢复全额个人消费）。

### 2.4 settle（到账登记）

- `amount_cents` 必填正整数分；`settled_at` 可选（缺省 now；`YYYY-MM-DD` 按 +08:00 12:00；无时区 `YYYY-MM-DD HH:mm[:ss]` 按 +08:00；否则 ISO）。`txn_id` 可选字符串。
- 若给 `txn_id`：须本人未删交易，否则 `404 txn_not_found`；非收入方向（`type!=='income'`）→ `400 txn_not_income`。这些校验先于报销单查找。
- 已 `settled` → `409 reimbursement_settled`；已 `written_off` → `409 reimbursement_written_off`；`amount_cents > remaining` → `400 amount_exceeds_remaining`（`extra:{remaining_cents, expected_amount_cents, settled_amount_cents}`）。
- 事务内：插入 `reimbursement_settlements(id=uuid, reimbursement_id, txn_id, amount_cents, settled_at)`；`settled_amount_cents += amount_cents`；`status = newSettled >= expected ? 'settled' : 'partial'`；乐观条件 `status IN ('open','partial')`，竞争失败 → `409 reimbursement_state_changed`。
- 关联的 `txn_id` 交易在 note 末尾追加 `【报销到账:<title>】`（已含不重复）；口径上该交易为「报销到账」不再计普通收入（按 settlement.txn_id 反查）。同一 txn 不强制唯一（文档约定一笔到账对应一笔结算）。

### 2.5 write-off（核销转个人承担）

- 表无 `written_off` 列：约定 **核销 = 把「当前剩余应收」全部转为个人承担，`status='written_off'`**，`W = expected_amount_cents − settled_amount_cents`（派生值，无新增列）。部分结算后再核销：`status='written_off'` 语义即「剩余全部核销」。
- `amount_cents` 可省略（=剩余）；若给出且 ≠ 剩余 → `400 amount_must_equal_remaining`（`extra:{remaining_cents}`）；非法/≤0 → `400 invalid_amount`。不支持部分金额核销。
- 已 `written_off` 再调 → `200 {...view, idempotent:true}`；已 `settled` 或剩余 ≤0 → `409 reimbursement_settled`。
- 事务内 `status='written_off'`、`note` 追加 `【核销】剩余 X.XX 元转个人承担`（已含 `【核销】` 不重复）、`updated_at`、`change_seq+1`。核销后不再计入应收，剩余部分计入个人消费。

---

## 3. 统一财务口径（一处口径：`server/src/modules/v19/reimburse.ts`）

### 3.1 记号与公式

对一笔支出交易 `T`（`type='expense'`, `confirm_status='confirmed'`, 未删）金额 `A`（元）；关联报销单（`reimbursements.source_txn_id = T.id`）的 `expected_amount_cents = E`（可报销部分，分）；已结算 `S = settled_amount_cents`（封顶 E）；`W = status==='written_off' ? E − S : 0`（剩余核销，分）。

```
个人真实消费（净消费） = A − E/100 + W/100
待报销应收           = (E − S − W) / 100
普通收入             = 0（报销到账 settlement 交易不计入）
```

- 例：A=600, E=50000 分 → 初始消费 100、应收 200、收入 0；
  - 到账 300 → 消费 100、应收 200、收入 0；
  - 再结算 200 → 消费 100、应收 0、收入 0；
  - 或到账 300 后把剩余 200 核销 → 消费 300（100+200）、应收 0、收入 0。
- 同一 `source_txn_id` 存在多张未删报销单时逐张累加其 expected/written_off（罕见，口径 = Σ）。

### 3.2 退款

- `kind='refund'` 且 `type='income'` 的已确认交易：净消费视角 **冲减对应分类**（`净 = 支出 − 退款`）：`expense -= 退款额`，该分类合计同减，`expense_count += 1`（净额非零时）；退款减少后的净消费/预算已用/分类合计/月度总支出均按净额。
- 归属分类 `resolveRefundCategory`：`related_txn_no` 命中本人未删交易 → 用该交易分类；命中不到 → 把 `related_txn_no` 当分类名；都没有 → 退款自身 `category`；空 → `未分类`。
- **现金流视角保留原值**：原始支出与退款分别列示（`cash_expense` 不减退款，`refund_total` 单列；分类的 cash 口径也不减）。
- 退款自身不是报销到账，也不计入普通收入。

### 3.3 报销到账与核销在报表中的呈现

- `kind` 为 `payment/income` 的到账交易若被某 `reimbursement_settlements.txn_id` 引用 → 计 `settlement_income_excluded`，**不计普通收入、不计支出**。同一到账交易即使被多张结算引用也只排除一次。
- 核销不产生交易：通过 `W/100` 加回个人消费（计入原支出交易所属分类与月份）。
- 应收余额 `receivables` 为当前未结清总额，**单独字段**，不计入支出/收入。

### 3.4 纯函数与聚合 API

- `reimbursementEffect(reimb, settlements?)` → `{expected_cents, settled_cents, written_off_cents, remaining_cents, expected_yuan, settled_yuan, written_off_yuan, remaining_yuan, status}`；`written_off_cents = status==='written_off' ? max(0, expected − settled) : 0`；`remaining_cents = max(0, expected − settled − written_off)`；`status`：`written_off` 保持，`settled≤0→open`，`settled≥expected→settled`，否则 `partial`。结算合计缺省取行上 `settled_amount_cents`，给了 settlements 则按其求和并封顶 expected。
- `personalConsumptionOfTxn(txn, reimb?)` → 元；`reimb` 可为单张效果或效果数组。非支出/金额 0 → 0。
- `computePeriodFinance(db, ownerId, fromUtc, toUtc)` → `{expense, income, expense_count, income_count, cash_expense, cash_expense_count, cash_income, cash_income_count, cash_categories, categories, income_categories, refund_total, reimbursed_offset, written_off_added, settlement_income_excluded}`（金额元 round2；交易条件：本人、未删、`confirm_status='confirmed'`、`occurred_at ∈ [fromUtc, toUtc)`）。
- `loadOwnerReimbLedger(db, ownerId)` → `{reimbs, settlements, effectsBySourceTxn: Map<txnId, Effect[]>, settlementTxnIds: Set<txnId>, receivableTotalCents}`（缺表安全空账本）。
- `summarizeReceivables(ledger)` → `{total_cents, total, count, outstanding_count, open_count, partial_count, settled_count, written_off_count, items:[…]}`。
- `resolveRefundCategory(refund, lookupTxnCategory)`、`isRefundTxn(txn) = txn.kind==='refund' && txn.type==='income'`、`normalizeCategoryName`、`round2`。

### 3.5 各出口接入

**reports.ts**：
- `queryTypeTotals` / `queryCategories` / `collectBudgetFacts` / `collectReportFacts` 的分类与支出/预算已用/收入全部改走 `computePeriodFinance`（月/季/年/自定义区间一致）。预算已用 = 净消费，含核销加回、扣退款、扣可报销部分；到账不计收入。
- `ReportFacts.finance`：`expense` 为净消费；新增 `refund_total`（有退款时出现）、`reimbursed_offset`（=Σ 可报销 expected，发生报销时）、`written_off_added`（有核销时）。
- `ReportFacts.receivables = {total, total_cents, count, outstanding_count, open_count, partial_count, settled_count, written_off_count, items:[{id,title,counterparty,status,due_date,source_txn_id,expected_amount_cents,settled_amount_cents,written_off_cents,remaining_cents,created_at}], drilldown:{route:'reimbursements', filter:{status:'open'}, label:'待报销应收：¥X（N 笔）'}}`（生成时点余额，当前未结清；单独列示不计入收支）。`facts.anomalies.drilldowns` / `facts.key_numbers` 中相应条目的下钻路由也指向 `reimbursements`。无报销/无退款时 `receivables` 为零值对象（`total:0, count:0, items:[]` + drilldown），其余旧字段数值与旧版完全一致（`facts.budgets` 未附加 `drilldown`，保持 server-vision-report 的既有结构）。
- `getReportTrendsForMember`：桶字段 `expense/expense_count/income/...` 默认 `view='net'` 净消费视角；`view='cash'` 为现金流视角（`cash_expense` 原值、`refund`/`refund_total` 单列）；净视角桶附加 `refund/reimbursed_offset/written_off_added`（非零才出现），`totals.net` 始终返回、`totals.cash` 在 cash 视角返回；`refund_total` 非零时 `totals.net.refund_total`（及 cash）单列。`drilldown` 既有字段与 `generate-stream` 未改动。

**ai-data.ts**：月总结与分类统计改走 `computePeriodFinance`（同口径）；`receivablesSummary` 存在且 `total_cents>0` 时增加独立行 `- 应收｜待报销应收 X.XX（N 笔未结清，单独列示，不计入支出/收入）`；到账不计普通收入；旧数据（无报销/无退款）输出不变。

**reconcile.ts（`/api/reconcile/today`）**：响应在旧字段（`date, items, needs_me_count, retrying_count, month`）基础上**追加**：
`month_spent`（净消费，元）、`month_income`（普通收入，元）、`month_refund`（本月退款合计）、`month_cash_expense`（现金流视角原始支出）、`month_reimbursed_offset`（本月可报销 expected 合计，元）、`month_written_off_added`（本月核销加回，元）、`receivables`（待报销应收余额，元）、`receivables_cents`、`receivables_count`、`finance_basis:'net_consumption'`。`month_spent = expense`（净消费），`month_cash_expense = cash_expense`；`month` 为北京自然月 `YYYY-MM`；无报销/无退款时这些字段为 0，不改变 `items/needs_me_count/retrying_count` 的既有取数。

---

## 4. 测试与验证

全部在临时 SQLite 库运行（`mkdtempSync` + `DB_PATH`，不触碰 `server/data/lifeos.db`），路由通过进程内 `registerV19FinanceRoutes(app)` 注册（`app.ts` 未改）。

| 检查 | 结果 |
|---|---|
| `npx tsc --noEmit` | 通过（exit 0） |
| `npx tsx scripts/check-v19-receipt.mts`（T19，71 项） | 全过 |
| `npx tsx scripts/check-v19-reimburse.mts`（T21，115 项） | 全过 |
| `npx tsx --test test/*.test.ts` | 55 tests / 55 pass / 0 fail |
| `check-reports.mts` | 45/45 |
| `check-ai-data.mts` | 74/74 |
| `check-v18-vision-report.mts` | 18 过 0 失败 |
| `check-recurring.mts` | 27 passed |
| `check-v17-p13.mts` | 84/84 |
| `check-payment-events.mts` | 35 passed |
| 其余回归 | check-v18-ai-tools、check-v18-fts、check-v18-search 73/0、check-v19-chat-c4 107/107、check-v17-core 128/128、check-period 27/27、check-txn-rules 31/31、check-recurring-logic 27/27、check-briefing 18/0、check-briefing-request 6/6、check-kitchen-insights 41/0、check-asset-insights 70/0、check-ai-plan 41/41、check-actions-batch 10/10、check-v20-assets-memories、check-prices、check-kitchen 71/0、check-sync 78/78、check-health 36/0、check-backup 63/63 均通过 |

T19 覆盖：24+16+12 优惠 5 实付 47 + pending 同额支付通知（`pe-47`）→ commit 后 transactions 只 1 笔 47、事件 resolved 指向该交易；购物清单 `is_done=1`；pantry `expiry_date = occurred_at+est_shelf_days`（缺省 3 天）；未分摊折扣 → `price_note='含整单优惠参考价'`，分摊条目正常价；同 `receipt_id` 重提幂等（四表行数不变，`idempotent:true`）；模拟 prices 单步失败（临时改只读/非法行）→ 其它三步 ok、`prices.ok=false`，`steps:['prices']` 重试后补齐且其它表不翻倍；不同 owner / 载荷不一致 → 409；无匹配事件时新建 1 笔 47 支出；自动匹配同额同日 pending 事件；`GET /api/receipts/commits/:id` 回执；金额/参数非法 400。

T21 覆盖：垫付 600 其中可报 500 → 建 expected 50000 关联源交易；到账 300 → 净消费 100、应收 200、收入 0；到账 200 → 净消费 100、应收 0、收入 0（reports 汇总/端点 + ai-data + reconcile 三处断言）；部分结算 300 后核销剩余 200 → 净消费 300、应收 0、预算/报表同步；未结算时核销 → 消费 = 全额；退款 200 餐饮 + refund 50 → 净视角餐饮 150 / 总支出 150，现金视角 200 + 退款 50 单列；无报销/无退款旧数据口径不变；隐私（B 看不到/改不了 A 的报销单、B 的 reports/ai-data 不含 A 的报销）；金额边界（超结算 400 `amount_exceeds_remaining`、0/负 → 400 `invalid_amount`、已 settled 再 settle 409、已 written_off 再 settle 409、核销金额不等于剩余 400、PATCH 已结算改 expected 409、DELETE 有结算 409）；非法 id/query → 400（超长路径参数由 Fastify 返回 414）。

### 4.1 既有断言的最小更新（口径变化）

- `server/test/v17.test.ts`：`/api/reconcile/today` 的响应 key 由旧的 4 个扩展为 15 个（追加 v1.9 财务摘要），两处「精确 key 集合 / 空账本 deepEqual」断言同步为包含追加字段的完整期望；未弱化（仍为精确集合/完整对象断言）。其它旧脚本断言零改动全部通过（旧数据下 `expense/income/categories/budgets` 数值不变）。

## 5. 已知边界与说明

- 小票「同额」匹配的时区口径：北京自然日 + 金额精确到分；不匹配跨日或金额不同的交易/事件。
- `price_records` 与 `receipt_commits` 目前靠 `ensureV19FinanceTables` 运行时建表；建议 lead 合入 schema（见 patch-request）。
- 核销无独立列：`written_off_cents` 为派生值（`expected − settled` when `written_off`），如需历史核销金额快照可后续加列，但当前报表/应收口径不依赖该列。
- 未改动 `schema.sql`、`db/index.ts`、`app.ts`、`package.json`、`.env`、`server/data/lifeos.db`、`app/`、`release/`；未 git commit。
