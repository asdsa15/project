# patch-request — server-finance（v1.9 财务/采购闭环）

`server-finance` 的代码（`modules/v19/receipt-commit.ts`、`modules/v19/reimburse.ts`、`routes/v19-finance.ts`、两份 `check-v19-*.mts` 与 `reports.ts` / `ai-data.ts` / `reconcile.ts` 的口径接入）均已落盘并通过验证。**唯一需要 lead 合入的是把 `registerV19FinanceRoutes(app)` 挂到 `app.ts`**；其余为可选 schema 收口。

## 1. 必须：`server/src/app.ts` 注册路由

`app.ts` 由 lead 持有，本代理未改。当前相关行：

- L10 `import { registerV17Routes } from './modules/v17/index.js';`
- L42 `import { registerSearchRoutes } from './routes/search.js';`
- L589 `  registerV17Routes(app);`
- L595 `  registerV20Routes(app);`

```diff
--- a/server/src/app.ts
+++ b/server/src/app.ts
@@ -40,6 +40,7 @@
 import { runAutomationRules } from './lib/rules.js';
 import { HttpError } from './lib/sync.js';
 import { registerSearchRoutes } from './routes/search.js';
+import { registerV19FinanceRoutes } from './routes/v19-finance.js';
 import { z } from 'zod';
 import { randomUUID } from 'node:crypto';
 
@@ -592,6 +593,7 @@
   await registerEventRoutes(app);
   await registerFamilyChatRoutes(app);
   await registerSummarizeRoutes(app);
+  registerV19FinanceRoutes(app);
   registerV20Routes(app);
   registerSearchRoutes(app);
```

`registerV19FinanceRoutes` 是同步函数 `(app: FastifyInstance) => void`，不依赖 `await`；放在 `registerV17Routes(app)` / `registerV20Routes(app)` 之间或 `registerSearchRoutes(app)` 之前均可。注册后新增的完整路径：

- `POST /api/receipts/commit`
- `GET /api/receipts/commits/:receipt_id`
- `GET /api/reimbursements`
- `POST /api/reimbursements`
- `GET /api/reimbursements/:id`
- `PATCH /api/reimbursements/:id`
- `DELETE /api/reimbursements/:id`
- `POST /api/reimbursements/:id/settle`
- `POST /api/reimbursements/:id/write-off`

（路由已在 `check-v19-receipt.mts` / `check-v19-reimburse.mts` 进程内以 `registerV19FinanceRoutes(app)` 自注册验证；`app.ts` 实际注册后无需恢复任何临时 Hack。）

## 2. 可选（非阻塞）：新表并入 `schema.sql` / 迁移

运行时由 `ensureV19FinanceTables(getDb())`（在 `registerV19FinanceRoutes` 首次调用时，以及 `commitReceipt` 内部）以 `CREATE TABLE IF NOT EXISTS` 保底创建；合入 schema 后行为不变。建议：

```sql
-- v1.9 小票一拍四联：幂等回执（关键列固定）
CREATE TABLE IF NOT EXISTS receipt_commits (
  receipt_id    TEXT PRIMARY KEY,
  owner_id      TEXT NOT NULL,
  payload_json  TEXT NOT NULL,
  payload_hash  TEXT NOT NULL,
  result_json   TEXT NOT NULL,
  created_at    TEXT NOT NULL,
  updated_at    TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_receipt_commits_owner ON receipt_commits(owner_id, updated_at DESC);

-- v1.9 商品价格历史（小票步骤 4 写入；缺表时仅 prices 步骤可失败、可重试）
CREATE TABLE IF NOT EXISTS price_records (
  id               TEXT PRIMARY KEY,
  owner_id         TEXT NOT NULL,
  item_name        TEXT NOT NULL,
  price            REAL NOT NULL,            -- 元
  unit             TEXT,
  qty              TEXT,
  store            TEXT,
  recorded_at      TEXT NOT NULL,
  price_note       TEXT,
  source           TEXT NOT NULL DEFAULT 'receipt',
  receipt_id       TEXT,
  receipt_item_key TEXT,
  txn_id           TEXT,
  created_at       TEXT NOT NULL,
  updated_at       TEXT NOT NULL,
  deleted_at       TEXT,
  change_seq       INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_price_records_owner_item ON price_records(owner_id, item_name, recorded_at DESC);
CREATE INDEX IF NOT EXISTS idx_price_records_receipt ON price_records(receipt_id, receipt_item_key);
-- 注意：FTS（search/fts.ts 等）把 price_records 当可选表读取 item_name/price/unit/store/recorded_at/price_note/source；若要把价格纳入全文检索，需另建对应 FTS 同步逻辑（本代理未改 FTS）。
```

若项目有「带 `change_seq` 的表自动建同步触发器」的约定，请给 `price_records` 补齐与其它业务表一致的触发器；`receipt_commits` 是服务端内部幂等表，不参与同步。

### 关于 `reimbursements` / `reimbursement_settlements`

- **未改**两表结构（`migrateV18` 已建列照用）。`written_off_cents` **不落列**：为派生值 `status='written_off' ? expected_amount_cents − settled_amount_cents : 0`（核销语义=把当前剩余全部转个人承担），报表/应收/视图均由 `reimbursementEffect` 统一计算。若未来需要「部分核销」或核销历史快照，可再加 `written_off_cents INTEGER NOT NULL DEFAULT 0` 列与相应 PATCH 规则；当前不需要。
- 无需新列、无需数据回填：无报销/无退款旧数据在 reports / ai-data / reconcile 的所有旧字段数值不变。

## 3. 口径接入已完成的共享文件（无需 lead 再改）

- `server/src/lib/reports.ts`、`server/src/lib/ai-data.ts`、`server/src/modules/v17/reconcile.ts`：已直接合入（`docs/v18/server-ai.md` 已存在、server-ai 已完成，故按分工直接修改 `ai-data.ts`；`reports.ts` 保留 server-vision-report 的 `drilldown`/`generate-stream` 改动并已验证）。
- `server/test/v17.test.ts`：仅两处 reconcile 响应的精确结构断言随新增 v1.9 字段同步（见 `docs/v18/server-finance.md` §4.1）；若 lead 收口时对 reconcile 响应字段有改动，请同步这两处。
- 未改 `schema.sql`、`db/index.ts`、`app.ts`、`package.json`、`.env`、`server/data/lifeos.db`、`app/`、`release/`；未 git commit。

详细 API 契约与验证结果见 `docs/v18/server-finance.md`。
