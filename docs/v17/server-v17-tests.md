# LifeOS 1.7.0 服务端 v17 集成测试记录

> 范围：`server/test/v17.test.ts`（本次新增，13 个 `node:test` 用例）。只写测试与文档，**未改动任何 `server/src` 文件**。

## 1. 运行方式与隔离

```powershell
cd "D:\AI AL\lifeos\server"
npx tsx --test test/v17.test.ts          # v17 新端点（13 项）
npx tsx --test test/places.test.ts       # 旧回归（8 项）
npx tsc -p tsconfig.json --noEmit        # 类型检查
npm run build                            # 同步 dist（含其他 agent 的 src 修复）
```

- 真实走 `buildApp()` + Fastify `app.inject`，不 mock 路由与数据库。
- 测试在**任何服务端模块动态 import 之前**写入临时环境变量：`DB_PATH`、`BACKUP_DIR`（均在 `os.tmpdir()/lifeos-v17-test-*/` 下）、`LOG_LEVEL=error`、`LIFEOS_ADMIN_KEY`、`LIFEOS_ADMIN_NAME`、`RATE_LIMIT_PER_MIN=1000000`（避免模块级限流桶在大量 inject 间触发 429）。不读、不写真实 `server/data` 与真实 `.env`。
- 每个用例在 `setup()` 里新建独立子目录并 `closeDb()` 后 `bootstrapAdmin()` + `buildApp()`；`after()` 里统一 `app.close()`、`closeDb()`、`rmSync` 清理临时目录。成员通过 `POST /api/members`（管理员）创建，各自拿到独立 API Key。

## 2. 用例清单与覆盖点（`server/test/v17.test.ts`）

| # | 用例 | 主要断言 |
|---|------|----------|
| 1 | 认证与身份 | `/healthz` 等公开端点匿名 200；无/错误 `X-API-Key`、或只带 `X-Member-Id`（含伪造管理员 id）一律 401 `unauthorized`；合法 Key 返回对应成员；`X-Member-Id` 不能覆盖 Key 身份；普通成员访问 `POST /api/members` → 403 |
| 2 | task-handoffs 创建 | 201；`owner_id`=当前成员、`status='offered'`、`version=1`、`accepted_by=null`、`receipt_no='HO-YYYYMMDD-XXXX'`；payload 伪造 `owner_id/status/version/accepted_by/receipt_no` 被忽略；`title` 必填及长度、未知/非法 `assignee_id`（不存在/为空/为自己）→ 400 `invalid_body`；`source_type/source_id/due_date/note` 校验；显式同 `id` 重复创建 → 409 `conflict` 且携带已有 `row` |
| 3 | task-handoffs 状态机（accept / complete） | 仅 assignee 可 accept（owner/C → 403 `invalid_transition`）；版本不符 → 409 `version_conflict` 携带最新 `row`；accepted 后不能再次 accept/decline/withdraw；accept 生成 `accepted_by`、回执号 `-A`、`responded_at`、`change_seq` 递增；仅 owner 或 assignee 可 complete（非参与人 C → 403）；owner 完成与 assignee 完成两条路径；completed 为终态（409）；并发两次 accept 基于同一版本恰好一成一败（409 `version_conflict`） |
| 4 | task-handoffs decline / withdraw / 校验 | 仅 assignee 可 decline、仅 owner 可 withdraw（其他成员/管理员若不在角色上 → 403）；declined/withdrawn 为终态；回执号不变、`accepted_by` 为空、`responded_at` 有值；不存在或已软删的行 respond → 404 `not_found`；respond 请求体校验矩阵（缺字段、未知 action、`expected_version` 非正整数、非法 action 大小写等）→ 400 `invalid_body` 且不改行 |
| 5 | task-handoffs 重复待交接 | 业务键 `(source_type, source_id, due_date)`（NULL 安全）+ 未完成（offered/accepted）且未软删 → 409 `duplicate` 并携带已有 `row`；不同 `assignee_id` 同业务键同样判重；`source_type/source_id/due_date` 任一不同不判重；已 declined/withdrawn/completed 或软删后同一业务键可再创建 |
| 6 | task-handoffs 写入通道与目录 | 通用 `POST /api/task-handoffs/sync`、`PUT/POST /api/task-handoffs`（无 id 的批量写）、`DELETE /api/task-handoffs/:id`、`POST /api/task-handoffs/:id/restore` → 405 `readonly`（或 405 `method_not_allowed`，按实现）；只有专用路由 `POST /api/task-handoffs`（创建）与 `POST /api/task-handoffs/:id/respond` 可写；`GET /api` 目录声明 `task-handoffs` 共享只读（`writable:false`、`visibility:'shared'`）；普通成员写他人记录/历史行被拒或软删被 405 拦截 |
| 7 | task-handoffs 列表 | 全员可见全部交接（共享资源，非参与成员 C 也可读，与 CONTRACT 的 `visibility:'shared'` 一致，不额外假设私人可见性）；按 `created_at DESC` 排序（最新在前）；keyset 模式同样可见 |
| 8 | fixed-costs/upcoming 日期窗口与 days 校验 | 固定 `today=2026-12-20`：`from=today`、`to=today+days-1`、闭区间；今天到期 → `expected`；第 N 天在窗口内、第 N+1 天不在；逾期按锚点是否早于 today 判定；`days` 缺省 30；非法值（`0/91/-1/1.5/1.0/abc/空/1e2/0x10/030/+5/5abc/1,2/重复参数/Infinity/巨大数`）→ 400 `invalid_query`；合法边界 `1`、`90` 可接受（实现 `parseDays` 会 trim 首尾空白，`' 5 '` 等价于 5，属宽松解析，不按错误断言）；`today` 非法格式 → 400 |
| 9 | fixed-costs/upcoming 周期展开与隔离 | 订阅 `weekly`（+7d）、`monthly/quarterly/yearly` 从锚点 `next_billing_date` 向后展开并按月夹取（31 日 → 2 月 28 日）；只从锚点向后、不回溯锚点之前；`lower` 固定 31 天回看、`to` 闭区间决定边界；未启用（`is_active=0`）或软删订阅不出现；周期规则仅 `type='expense'`、`is_active=1`、未软删且 `owner_id`=当前成员可见；`day_of_month` 夹取到月末；`start_date/end_date` 过滤；`days=8/10/31/60/90` 边界；管理员与成员 B 的规则互不可见，订阅（共享）双方可见；展开过程不改写规则行；全程不写 `transactions/payment_events` |
| 10 | fixed-costs/upcoming charged 匹配 | 仅 `owner_id`=当前成员、`type='expense'`、`kind<>'transfer'`、未软删、`confirm_status` 等不影响匹配；按北京时间自然日 `date(occurred_at,'+8 hours')` 落在 `due_date` ±1 天内；金额按分四舍五入相等；±2 天不匹配；仅本人交易可核销（管理员支出不会核销 B 的订阅）；transfer 类型支出不核销；已软删交易不核销；`charged_total/expected_total/overdue_total` 及计数与逐项重算一致；调用前后 `transactions` 行数不变（只读） |
| 11 | reconcile/today | `GET /api/reconcile/today` 返回 `{date, items, needs_me_count, retrying_count}`；`date` 为北京今日（或可断言为合法 `YYYY-MM-DD`）；`payment_events`（status pending/retry/retrying）→ `needs_me`/`system_retrying`；`transactions` 中 `confirm_status='pending'` → `needs_me`；疑似重复（同类型同金额 10 分钟内；同对手方同日多笔）优先标 `duplicate_suspect`；已被支付事件关联的交易不重复出现；排序：`needs_me` 在前（`occurred_at DESC`），再 `system_retrying`；只含本人记录，B 看不到 A 的支付事件/待确认交易/疑似重复；管理员也看不到成员的 reconcile 条目；调用只读（不写库，不生成交易/不修改状态） |
| 12 | trips 共享/分人展示 | B 创建 `visibility='self'` 行程：仅 B 可读/改/删/keyset 列表/`includeDeleted` 可见；家人 C 与管理员 admin 列表、keyset、单条 GET、PUT、DELETE 全部不可见（GET/PUT/DELETE → 404 `not_found`，不泄露存在性）；`visibility='family'`（缺省）全员可读，仅 owner/admin 可改/删，普通成员 C 修改/删除 → 403 `forbidden` 且数据不变；admin 可改他人 family 行程但 `owner_id` 保持原 owner；新建时 `owner_id` 强制当前成员、`rev` 强制 1、`visibility` 缺省 `family`、`companion_ids_json` 规范化；**已存在且 rev 非空的行缺少/空串/null `rev` → 409 `rev_conflict` 携带最新 `row` 且不覆盖数据**；旧 rev → 409 `rev_conflict`；带正确 rev 的部分编辑 rev+1 且未提交字段保留；非法 `companion_ids_json` → 400 `invalid`；同行人同步（新增/移除软删/重新加入复活并保留原 status/hidden、`updated_by` 为操作者）；历史 `owner_id=NULL` 老行程全员可见、任意成员可改且不被编辑者认领 |
| 13 | trip-participants / trip-memories | 子资源可见性跟随父行程：B 的 self 行程的同行行与记忆对 admin/C 在列表、keyset、`includeDeleted` 与单条（复合主键 `trip_id\|member_id`）均不可见/404；family 行程全员可读；`trip-participants`：普通成员只能维护自己的同行信息，admin/owner 可维护任意同行；对不可见 self 行程写入 → 403 且不落库；`updated_by` 强制为当前操作人；`trip-memories`：仅作者本人或 admin 可改/删，其他成员对可见 family 行程的新增/修改/删除被拒（403/404）；父行程不可见时单条读/写 404；软删行为符合实现 |

## 3. 最终结果（2026-12-20 本机）

| 命令 | 结果 |
|------|------|
| `npx tsx --test test/v17.test.ts` | **13 tests / 13 pass / 0 fail**（约 2.2s） |
| `npx tsx --test test/places.test.ts` | **8 tests / 8 pass / 0 fail**（回归通过） |
| `npx tsc -p tsconfig.json --noEmit` | exit 0 |
| `npm run build` | exit 0（`dist/db/schema.sql` 等已同步） |
| `npx tsx --test test/*.test.ts`（整库） | **33 tests / 33 pass / 0 fail**（含另一 agent 的 `fixed-costs-v17.test.ts`） |

> 说明：`v17.test.ts` 的编写过程与并行修复的 `src` 改动同步适配；最终一轮在上述命令下全绿。`server/src` 的最终改动来自其他 agent（handoffs、fixedCosts、reconcile、sync 的可见性/rev 校验、路由等），本文件不重复列出。

## 4. 适配记录（实现后来演进导致测试期望调整）

- `GET/POST task-handoffs`：创建响应 `row` 带 `change_seq`，单条 `GET /api/task-handoffs/:id` 的 `row` 不带 `change_seq`（实测）；`change_seq` 递增断言取创建/respond 响应里的值。通用 GET 单条对软删行仍返回 200（沿用旧资源 `findRow` 不过滤 `deleted_at` 的行为），respond 对软删行返回 404；测试只断言状态迁移未生效。
- `task-handoffs` 的 `complete` 权限：发起人 admin 同时是 `owner_id`，因此管理员以 owner 身份 complete 返回 200（最终完成权来自 owner/assignee 角色，而不是管理员角色）；非参与人的普通成员与管理员一律 403。
- `fixed-costs/upcoming` 的 `summary` 后来追加了 `skipped_count/skipped_total`（扣款调整/跳过功能），基础字段断言通过 `coreSummary()` 只比较 `expected_total/charged_total/overdue_total/overdue_count/expected_count`，避免扩展字段导致误报；`items` 也新增了 `base_amount/skipped/adjustment_version/possible_duplicate(s)` 等字段，测试只断言基础字段与逐项重算。
- 订阅/周期规则只从锚点（`next_billing_date` / `start_date`）向后展开，`lower` 仅作下界；因此旧断言中「锚点之前的历史期次也展开」的做法已按实现与契约（只预测未来）改为不回溯。
- `parseDays` 对首尾空白 `trim`（`' 5 '` → 5），测试不再把带空白数字当非法值。
- 行程 `rev`：按 P0 要求，`src/lib/sync.ts:384-401` 已改为「已存在行 rev 非空时，缺失/空串/null rev → 409 `rev_conflict`（`reason:'rev_required'`）并携带最新 `row`」；`v17.test.ts` 对应步骤（约 L1796-1812）已断言 409 且数据未被覆盖，其后更新带正确 `rev`。

## 5. 未覆盖 / 存疑（如实说明）

1. **重复待交接的业务键**：CONTRACT 写的是「同一 `source_type + source_id + due_date` 且未完成」，实现按此判重、**不包含 `assignee_id`**；因此同一来源给不同 `assignee` 的未完成交接会被判 `duplicate`。测试按当前实现/契约字面断言；若产品预期允许「同一 source 给不同 assignee」，需要产品确认并同时改契约与实现（未擅自修改）。
2. **软删行的通用 GET**：`GET /api/task-handoffs/:id` 对软删行仍 200（旧资源通用行为），CONTRACT 未明确软删后单条 GET 是否应 404；测试仅验证 respond 返回 404 且状态未迁移，未强行断言通用 GET 的软删语义。
3. **handoffs 可见性**：`task-handoffs` 在资源注册表为 `visibility:'shared'`，所以所有家庭成员都能 GET 列表/单条（只是不能写非自己的状态迁移）。CONTRACT 未写「仅 owner/assignee 可见」，测试未假设该规则；若产品认为交接应仅双方可见，需要更新契约与 `resources.ts`。
4. **`fixed-costs/upcoming` 的新扩展**（`skipped_*` 汇总、`POST /api/fixed-costs/adjustments` 的 skip/set_amount/restore、`possible_duplicates`/`duplicate_groups`、`preview` 等）不在 `v17.test.ts` 中逐项断言，由另一份 `test/fixed-costs-v17.test.ts` 覆盖；本文件只保证基础口径不回归。
5. **reconcile**：只覆盖服务端 `GET /api/reconcile/today` 的聚合/隔离/只读；outbox 上报、通知投递、客户端展示不在服务端测试范围。`reconcile` 中 `next_retry_at` 与 `retry_count` 对 `system_retrying` 的细分以实现/契约为准，测试对支付事件的分类断言以当前实现为准。
6. **认证/限流**：为避免模块级限流桶影响 inject 用例，测试把 `RATE_LIMIT_PER_MIN` 调高，未覆盖 429 限流路径（另属通用中间件，不在 v17 范围）。
7. **历史无主行程**（`owner_id IS NULL`）属于迁移兼容分支，按实现行为覆盖；CONTRACT 未单独描述。
