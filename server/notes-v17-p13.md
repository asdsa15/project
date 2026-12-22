# server-p13 实现备注（v1.7 P1.3：交接 / 固定开销 / 今日待核对）

## reconcile 数据来源（GET /api/reconcile/today，只读）

- 金额单位统一为**元**（两位小数）：`payment_events.amount_cents ÷ 100`；`transactions.amount` 原样（元）。`amount_cents` 为空（待补金额）时不输出 `amount`。
- `payment_events.status = 'pending'`（待补金额 / 待处理，owner = 当前成员、未删除）→ `kind: 'payment_pending'`, `status: 'needs_me'`。
- `transactions.confirm_status = 'pending'`（未删除）→ `kind: 'bill_pending'`, `status: 'needs_me'`。
- 疑似重复（同成员、未删除、`kind <> 'transfer'` 的流水）：A) 同金额（分）+ 同方向 + 发生时间差 ≤ 10 分钟 → 只标后发生的；B) 同商户（`counterparty` 去空白、忽略大小写）+ 同北京日（`date(occurred_at,'+8 hours')`）≥ 2 笔 → 只标后发生的。→ `kind: 'duplicate_suspect'`；同一交易既待确认又疑似重复时只出一条，优先 `duplicate_suspect`。
- 已被待处理支付事件 `linked_txn_id` 指向的交易不重复列出；`items.key` 为 `payment_event:<id>` / `transaction:<id>`。
- 系统重试态：当前 schema 的 `payment_events.status` 只有 `pending/recorded/resolved/ignored`，且无 `retry_count`/`next_retry_at` 列，故服务端没有可判定的系统重试态，`retrying_count` 恒为 0；发件箱重试由 App 自行合并。代码已预留：若将来出现 `status` 为 `retry/retrying` 或 `retry_count > 0` / `next_retry_at` 非空，则归入 `status: 'system_retrying'`（`kind: 'payment_retry'`）。
- `date` 为北京今日；未结清项（待确认、疑似重复、待处理事件）不按发生日期截断。`kind: 'transfer'`（内部划转/还信用卡）不参与疑似重复判定，避免“消费 300 后还信用卡 300”被误报。
- 排序：`needs_me` 在前、`system_retrying` 在后，组内按发生时间倒序。

## 固定开销口径（GET /api/fixed-costs/upcoming）

- 窗口 `[from=today, to=today+days-1]`（北京日期，闭区间；`days` 默认 30，1..90）。另回看 `[today-31, today-1]` 内的未匹配发生项用于 `overdue`（固定 31 天，不随 days 变化）。
- 来源：启用中的订阅（`subscriptions` 是家庭共享表，现无 `owner_id`，全员可见；“自己的订阅”按家庭共享订阅理解；若将来加 `owner_id` 列则自动只取本人或 NULL 行）+ 当前成员自己的启用中 `type='expense'` 周期规则（周期收入不是固定开销）。
- 订阅按 `billing_cycle` 展开（weekly +7 天；monthly/quarterly/yearly 从锚点日加 1/3/12 个月并夹到短月月末，每期从锚点计算不漂移）；周期规则按月 + `day_of_month`（短月夹到月末，限定 start_date..end_date）。无法解析的周期/日期/金额跳过（见 fixedCosts.ts 注释）。
- `charged`：存在同成员、未删除、`type='expense'`、`kind<>'transfer'`、北京发生日与到期日相差 ≤ 1 天、金额（分）相等的流水；否则 `due_date < 今天` → `overdue`；否则 `expected`。
- `summary` 的 5 个字段均按本清单 items 汇总；金额为分四舍五入后的元（JSON number，两位小数精度）。
- 可选 `today=YYYY-MM-DD` 查询参数仅供离线验收固定“今天”，App 不传。

## 交接实现备注（/api/task-handoffs）

- 重复判定：同 `(source_type, source_id, due_date)` 且 `status IN ('offered','accepted','completed')`、未删除 → 409 `{error:'duplicate', row}`；`due_date` 用 SQLite `IS` 比较，两端均 NULL 视为同一到期日。
- `respond`：先比版本（不等 → 409 `version_conflict`），再比状态（不合法 → 409 `invalid_transition`），再比角色（不合法 → 403 `invalid_transition`），错误体均带最新 `row`。条件 `UPDATE ... WHERE id=? AND version=? AND status=?` 以 `changes` 判定；并发落败者回读最新行，版本已变返回 `version_conflict`。
- 回执号：创建 `HO-YYYYMMDD-XXXX`（北京日期 + 4 位随机，避开 I/O/0/1，查重）；接受后为原回执加 `-A`。`decline/withdraw` 只写 `status/version/responded_at/updated_at`；`complete` 保留接受时的 `accepted_by/receipt_no/responded_at`。
- admin 无特权，严格按“仅 assignee / 仅创建人 / 创建人或 assignee”判定。
