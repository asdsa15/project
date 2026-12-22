# 记账准确性核心（v1.6 · A.1）

> 对应总方案 A.1「支付识别与记账准确性」：场景矩阵拆分、红包待补金额收件箱、内部划转不计收支、服务端 `payment_events`、
> CSV/识图写事件、Flutter 收件箱页。写入范围仅限本模块文件与共享文件（`schema.sql` / `db/index.ts` / `resources.ts` / `app.ts`）的最小改动；
> 未触碰 `MainActivity.kt`、`main.dart`、`profile_page.dart`、`ai_chat_page.dart`、`pubspec.*`、`package.json`。

## 1. 交付清单

| 层 | 文件 | 说明 |
| --- | --- | --- |
| Kotlin 解析 | `app/android/app/src/main/kotlin/com/lifeos/lifeos_app/PaymentParser.kt` | 六类场景 `kind`、优惠券/红包拆分、`needsAmount` / `excludeFromLedger`、交易号/原交易号、对方/商户；`RULE_VERSION = payment-rules-2026.12.21.1` |
| Kotlin 监听 | `app/android/app/src/main/kotlin/com/lifeos/lifeos_app/PaymentNotificationListener.kt`（仅支付事件处理） | 新事件队列 `payment_events_json` + 去重 + 尽力上传 `POST /api/payment-events`；可入账的仍走旧 `queue_json` |
| Kotlin 单测 | `app/android/app/src/test/kotlin/com/lifeos/lifeos_app/PaymentParserTest.kt` | 61 例 JUnit4（含原有测试） |
| 服务端核心 | `server/src/lib/payment-events.ts`（新） | 类型/枚举/归一、去重哈希、创建/查询/resolve/ignore/delete、识图 prompt 与解析归一 |
| 服务端路由 | `server/src/routes/payment-events.ts`（新） | `/api/payment-events*` 6 个端点 |
| 服务端导入 | `server/src/lib/import-csv.ts`、`server/src/routes/import.ts` | CSV 新增 `kind` 列（`payment/transfer/red_packet/refund/auto_debit/internal_move`），红包缺金额/内部划转只写 `payment_events` |
| 共享文件（最小改） | `server/src/db/schema.sql`、`server/src/db/index.ts`、`server/src/lib/resources.ts`、`server/src/app.ts` | `payment_events` 表与索引、`transactions.kind/counterparty/related_txn_no`、幂等迁移（保留数据与 `change_seq` 触发器）、`RESOURCES` 枚举、注册路由 |
| 端到端脚本 | `server/scripts/check-payment-events.mts`（新） | 35 项断言，临时库直调服务 |
| Flutter 服务 | `app/lib/services/payment_inbox_service.dart`（新） | 模型、纯逻辑（金额解析/文案/容错解析）、`PaymentInboxApi` 抽象、`PaymentInboxService` HTTP 客户端 |
| Flutter 页面 | `app/lib/pages/payment_inbox_page.dart`（新） | 公开 `PaymentInboxPage`，可被后续页面直接 push（未改 `main.dart` 路由） |
| Flutter 测试 | `app/test/payment_inbox_test.dart`（新） | 37 例：纯逻辑 + MockClient 服务 + Widget 交互 |
| 文档 | `docs/v16/payments.md`（本文件） | |

## 2. 场景矩阵（A.1）

| kind | 触发特征（优先级从高到低） | 方向 `type` / `direction` | 金额 | 入账行为 |
| --- | --- | --- | --- | --- |
| `refund` | 退款/退回/退还/退票/返现/原路退/冲正/refund；且非「退款失败/申请中」 | `income` / `refund` | 取**实际退款金额**（关键词金额/通用金额），部分退款按通知金额记一笔收入，不冲减原支出 | 立即入账（旧队列），`transactions.kind=refund`，`isRefund=true` |
| `internal_move` | 信用卡/花呗/白条/借呗还款、零钱提现/充值、零钱通/余额宝转入转出、理财申购/赎回、本人账户互转等；且非退款 | `expense` 或 `income`（仅展示）/ `unknown` | 有金额则 `amountCents=金额`；无金额通知不产生事件（`parse` 返回 `null`） | `excludeFromLedger=true` → **只写事件不计收支**，事件队列 `status=recorded`，不写 `transactions` |
| `red_packet` | 红包字样，且非退款/内部划转；支付账单中的「红包抵扣/红包抵现」视为优惠券不单独成事件 | 发红包：`expense/expense`；领取/收到：`income/income` | 有「红包金额/¥x/元」则记金额；**否则 `needsAmount=true`、`amountCents=0`、`actualPaidCents=null`** | 缺金额：只入事件队列，服务端 `amount_cents NULL`、`needs_amount=1`，**补金额后才生成收入记录**；有金额：按普通可入账事件处理 |
| `transfer` | 转账/群收款/AA收款；且非上述 | 支出词（向…转账/转给/已转出/发起转账/付款给…）→ `expense`；收入词（收款/已收钱/到账/收到/向你转账/确认收款）→ `income`；同时出现时以更明确的收入信号为准 | 净额/收款金额/通用金额 | 普通入账；`transactions.kind=transfer`，保留 `counterparty` |
| `auto_debit` | 自动扣款/自动续费/自动缴费/代扣/免密扣款/连续包月/自动充值等；且非上述 | `expense` / `expense` | 同普通支付（优惠券后实付） | 普通入账；`transactions.kind=auto_debit` |
| `payment` | 其余支付/消费/收款（需通过支付语境闸门） | 收入词且无支出词 → `income`；否则 `expense` | 见 2.1 | 普通入账；`transactions.kind=payment` |

`PaymentParser.Result` 新增字段：`kind`、`counterparty`、`serialNo`、`relatedTxnNo`、`needsAmount`、`excludeFromLedger`、`couponCents`、`redPacketCents`、`actualPaidCents`、`appliedRules`；派生属性 `direction`、`writesTransaction`。原有字段（`title/amountCents/category/type/merchant/isRefund`）与构造默认值保持兼容。

### 2.1 优惠券 / 红包抵扣拆分（不重复记支出）

- 仅 `payment` / `auto_debit` / `transfer` 场景扫描优惠（`优惠券/优惠金额/立减/满减/抵扣券/折扣/减免/红包抵扣/红包抵现/已用红包`、`红包抵扣¥x`、`红包抵扣5元` 等），**普通红包本身不算优惠券**。
- 多个正则会命中同一段文本（如「红包抵扣¥5」）：按起点排序后重叠区间只采纳一次，累计 `couponCents`，并把优惠片段从工作文本中抹掉，避免被当作主金额。
- 主金额优先级：① 净额关键词（实付/实际支付/付款金额/退款金额/实际到账/实收…）→`amountCents` 直接采用；② 到账/收款金额；③ 总额关键词（订单金额/原价/合计/消费金额…）→ `总额 − couponCents`（仅当总额 > 优惠）；④ 通用金额（`¥x`/`x元`/关键词金额）：原文出现「已支付/已付款/实付/支付成功/扣款成功…」等净额语义时直接采用，否则 `通用金额 − couponCents`。
- 结果：`amountCents` 即入账金额（实付/实收），`couponCents` 单独保留，`actualPaidCents` 与之一致（缺金额为 `null`）。「红包抵扣¥5.00 已支付¥25.00」→ `amountCents=2500, couponCents=500`，不会二次扣减。
- 纯优惠券/立减金到账、领取成功、过期提醒通知（无交易证据词）→ 非支付，`parse` 返回 `null`，不会记成收入。

### 2.2 否定与闸门

- 失败/取消/关闭/已过期/支付超时等 → `null`；待支付/等待付款/退款申请中 → `null`（红包「待领取」与内部划转还款提醒不在此列）。
- 银行 App / 银行短信在监听侧额外要求 `looksLikePayment` 且含银行特征词。
- 日期时间、长单号/交易号在金额提取前先剥离，避免被当作金额；`parseMoneyToCents` 支持 `1,234.56` / `12` / `0.01`，拒绝非法格式。

## 3. 监听服务（`PaymentNotificationListener`）

- 解析成功后计算：`text_hash`（文本版本）、`notification_key_hash`（包名+key+id+tag）、`dedupSource`（有交易号用交易号，否则 `包名|kind|type|金额|对方|分钟桶`）、`dedup_hash`（有交易号 `sha256(dedupSource)`，否则混入通知身份）、`event_id`。
- 构造事件 JSON：`event_id, kind, direction, type（退款为 refund）, amount_cents（缺金额为 NULL）, amount, needs_amount, exclude_from_ledger, status（内部划转 recorded，其余 pending）, category, note, occurred_at, dedup_hash, merchant, counterparty, transaction_no, related_txn_no, coupon_cents, red_packet_cents, channel, source, package_name, rule_version, post_time, minute_bucket, text_hash, notification_key_hash`。
- **分流**：`Result.writesTransaction == true`（非内部划转、非待补金额、金额 > 0）→ 照旧进 `queue_json`（旧版 Dart 待确认队列，字段向后兼容，新版可透传 `kind/counterparty`）；否则（红包待补金额、内部划转）→ 只进新队列 `payment_events_json`（同 prefs `lifeos_pending_tx`，按 `dedup_hash` 去重，上限 200 淘汰最旧），**绝不进旧交易队列**，避免普通支出重复记或内部划转计入收支。
- 上传：`payment_events_json` 变更后后台线程（单飞 `AtomicBoolean`，daemon）逐条 `POST {server}/api/payment-events`，带 `X-API-Key`。载荷只含结构化字段（`kind, direction, amount_cents?, occurred_at, channel, source='notification', package_name, merchant, counterparty, transaction_no, related_txn_no, note, rule_version, dedup_key`），**不含通知原文 `raw_text`**。配置取自 `FlutterSharedPreferences` 的 `flutter.server_url` / `flutter.api_key`；任一为空则保留队列待下次。响应 200/201/409（已存在）出队；400/422 跳过但不删除、不阻断后续；网络错误/401/403/408/429/5xx 立即停止并保留剩余条目，下次通知再试。
- `queue_json` / `review_queue_json` 的旧队列语义、常量与健康检查读取的 key 均未变（`getCaptureHealth` 的 `pending_payment_count` 仍只统计 `queue_json`）。

## 4. 服务端

### 4.1 表结构

`payment_events`（私有资源，owner 隔离，`id TEXT PK`）：`owner_id, kind, direction, status（pending/recorded/resolved/ignored）, amount_cents NULL, needs_amount, exclude_from_ledger, channel, source, package_name, merchant, counterparty, note, transaction_no, related_txn_no, dedup_hash, rule_version, raw_text NULL, occurred_at, resolved_at NULL, linked_txn_id NULL, created_at, updated_at, deleted_at NULL, change_seq`。
索引：`ux_payment_events_dedup(owner_id, dedup_hash) WHERE dedup_hash IS NOT NULL AND deleted_at IS NULL`（唯一）、`ix_payment_events_owner_status(owner_id, status, occurred_at)`。

`transactions` 新增：`kind TEXT`、`counterparty TEXT`、`related_txn_no TEXT`。迁移在 `db/index.ts` 的 `ensurePaymentEventSchema`（名称以源码为准）：新库 no-op；老库 `ALTER TABLE ... ADD COLUMN` 补列，再用「新表 → 复制 → 删除 → 改名 → 重建索引/触发器」重建以带上新列，**完整复制旧行（含 `id`、`change_seq`、时间戳）并重建 `change_seq` 触发器与索引**；全部在事务中，重复打开幂等，不丢数据。

`RESOURCES`：`payment-events`（表 `payment_events`，private，由专用路由写入）；`transactions` 的 `columns/input` 枚举加入 `kind/counterparty/related_txn_no`；`payment_events` 列入 `AUTO_CHANGE_SEQ_TABLES`（以源码为准）。

### 4.2 `/api/payment-events` 端点（均需登录鉴权，按 `req.member.id` 隔离，非本人事件按 404 处理）

| 方法/路径 | 说明 |
| --- | --- |
| `GET /api/payment-events/inbox?status=&kind=&limit=` | `status`（**精确匹配**）：`pending`（默认，仅 pending；`recorded` 不包含在内，需单独查询）/ `recorded`（内部划转等已记录、尚未 resolve 的事件）/ `resolved` / `ignored` / `all`（不过滤状态）；非法 status/kind → 400 `invalid_status` / `invalid_kind`。`kind` 可选六类或 `all`；`limit` 默认 100，范围 1–500；按 `occurred_at DESC, created_at DESC, id DESC` 返回 `{ items, count }`，已软删不返回。 |
| `POST /api/payment-events` | 创建/去重。body：`kind` 六类之一（未知→`payment`），`direction` 四类（未知→按 kind 推断），`amount/amount_cents` 可选（缺→`needs_amount=1, amount_cents=NULL`；红包缺金额为合法待补事件，其它字段校验见 `createPaymentEvent`），`occurred_at`、`channel`（notification/wechat/alipay/sms/bank_app/csv/manual… 归一）、`source`、`merchant/counterparty/note/transaction_no/related_txn_no/raw_text/dedup_key`。`dedup_hash` 由 `ownerId + 去重键` 计算；响应 `{ created, event }`：新建 `created: true` + HTTP 201，命中现有未删事件（含并发唯一索引兜底后的重查）`created: false` + HTTP 200，不报错。`internal_move` 落库即 `status=recorded, exclude_from_ledger=1, direction=unknown`，不计收支；待补金额事件 `status=pending, needs_amount=1, amount_cents=NULL`。 |
| `POST /api/payment-events/:id/resolve` | 补金额/确认入账。body 可带 `amount`（元，可两位小数）或 `amount_cents`（分，整数）——二选一带正数校验（上限 `MAX_AMOUNT_CENTS=100_000_000_000`）；不带金额则用事件已有金额。缺金额 → `400 amount_required`；已 `ignored` → `409 event_ignored`。**`internal_move`**：只更新金额/`needs_amount=0/status=resolved`，不生成交易（已有金额且未改金额的 `recorded` 事件幂等返回、状态保持 `recorded`）。**其余 kind**：在事务内用 `dedup_hash='pe-txn:<eventId>'` 唯一键创建一条 `transactions`（`type`：红包按事件方向（未知按收入）、退款恒 `income`、其余按方向（未知按支出）；`amount=amount_cents/100`；`category=NULL`；`source`：红包 `manual`、通知 `auto_notification`、CSV `import`、其余 `manual`；`confirm_status='confirmed'`；`note` 红包「由红包补全」/其余「由支付事件补全」；`kind/counterparty(取 counterparty??merchant)/related_txn_no`；`occurred_at=事件 occurred_at`），随后事件 `status=resolved, needs_amount=0, resolved_at, linked_txn_id, direction` 归一。**幂等**：已 `resolved` 的再次请求（含重复补金额）直接返回原事件、原关联交易与 `idempotent: true`，绝不生成第二笔；并发下由唯一索引 + `INSERT OR IGNORE` + 重查兜底。返回 `{ event, transaction, idempotent }`（201/200）。 |
| `POST /api/payment-events/:id/ignore` | `pending/recorded → ignored`（只更新 `status` 与 `updated_at`，`resolved_at` 保持 NULL）；重复忽略幂等返回 `{ event, idempotent: true }`；已 `resolved` → `409 event_resolved`（不能忽略已入账事件）。 |
| `DELETE /api/payment-events/:id` | 软删事件（`deleted_at`）；已 `resolved` 的关联交易**保留**（`linked_transaction_kept: true`）；重复删除幂等 `{ deleted:false, already_deleted:true, ... }`。 |
| `POST /api/payment-events/recognize-image` | 截图识图。body：`{ image_base64, mime?, event_id? }`（zod 校验；base64 解码校验，≤ 2MB，不落盘）。未配置 LLM → `503 llm_not_configured`。调用 `meteredCompletion(req.member.id, 'payment-image', messages, { temperature: 0.1, maxTokens: 1200, jsonMode: true, timeoutMs: 75000 })`（`messages` 来自 `buildPaymentEventRecognizeMessages(dataUrl)`，内含 `PAYMENT_EVENT_RECOGNIZE_PROMPT`）；失败时 429 原样抛出，其余 `502 recognize_failed`。`normalizePaymentEventRecognition` 永不抛异常，只输出白名单字段。**带 `event_id`** → `fillPaymentEventFromRecognition` 仅把识别字段回填到该事件（按 owner 隔离）的空/unknown 位置，绝不创建交易、不改 `status` 为 `resolved`、不自动入账；不带 `event_id` → `createPaymentEventFromRecognition` 新建（去重；红包缺金额为待补、内部划转为 recorded 不计收支）。两者响应均含 `fields, warnings, model, usage, event, created, auto_posted: false`。 |

方便其他路径调用：`normalizePaymentEventKind/Direction`、`parseAmountInput`、`createPaymentEvent`、`resolvePaymentEvent`、`ignorePaymentEvent`、`deletePaymentEvent`、`fillPaymentEventFromRecognition`、`createPaymentEventFromRecognition`、`normalizePaymentEventRecognition`、`buildPaymentEventRecognizeMessages` 均从 `server/src/lib/payment-events.ts` 具名导出。

### 4.3 CSV 导入

- `parseImportCsv(csv)` 在保留原有列的基础上识别 `kind` 列（中英文别名归一，未知按 `payment`）；`red_packet` 允许金额为空（`amountCents=null, needsAmount=true`）或金额列非数字时待补；`internal_move` 标记 `excludeFromLedger=true`；输出 `ParsedImportCsv` 增加 kind 汇总。
- `importTransactions(db, member, csv)`：原可入账行照旧写 `transactions`（带 `kind`、`counterparty`）；需要走事件的行（待补金额红包、`internal_move`，以及显式标为事件的行的内部划转）只写 `payment_events`（`source='csv'`，`channel='csv'`，`rule_version='csv-import-2026.12.21.1'`，`paymentEventImportDedupHash` 去重，`status`：内部划转 `recorded`/`exclude_from_ledger=1`，待补红包 `pending`/`needs_amount=1`/`amount_cents=NULL`），不写 `transactions`、不进入收支。返回体新增可选 `payment_events: { created, skipped }`（`imported/skipped` 仍只统计 `transactions`）。`/api/transactions/import` 路由签名与响应保持兼容。

## 5. Flutter

### 5.1 `payment_inbox_service.dart`

- 纯函数：`normalizePaymentKind` / `paymentKindLabel`（消费/转账/红包/退款/自动扣款/内部划转）、`normalizePaymentStatus` / `paymentStatusLabel`（待处理/已记录/已入账/已忽略）、`paymentDirectionLabel`、`paymentChannelLabel`、`formatYuanFromCents`、`parseYuanInputToCents`（容忍 `¥`、千分位、「元」；正数、最多两位小数、≤ `kPaymentEventMaxCents`）、`parseInboxResponse`、`parseEventEnvelope`。
- `PaymentEventItem`：`tryFromJson` 从不抛异常；兼容 `amount_cents` 缺失时由 `amount`（元）换算；`status` 未知归一 `pending`；`direction` 缺失按 `kind` 推断（red_packet→income、internal_move→unknown、refund→refund、其余 expense）。派生：`isOpen`（pending/recorded）、`awaitingAmount`（`needsAmount || amountCents == null`）、`canResolve`、`canIgnore`、`displayTitle`、`amountText`（`¥12.50` 或「金额待补」）、`linkedText`（「已生成账目 txn_x」）。
- `PaymentInboxApi` 抽象 + `PaymentInboxService`（`http.Client` 可注入、`configLoader` 可注入、`timeout` 默认 15s；`static final instance`）：默认从 SharedPreferences `server_url`/`api_key` 读配置，自动去尾部 `/`；**不读取 `.env`**；请求带 `X-API-Key`（仅非空时）。`listInbox / resolveEvent / ignoreEvent / deleteEvent`；`resolveEvent(id, amountCents: null)` 发送 `{}`（按已有金额确认）；错误统一为 `PaymentInboxApiException(statusCode, message, code)`：超时/网络异常/未配置服务器 → `statusCode=0` 中文提示，HTTP 错误优先展示服务端 `message`，否则按状态码给通用文案（401/403/404/409/429/5xx），非 JSON 响应安全回退，不泄漏任何密钥。

### 5.2 `payment_inbox_page.dart`

- `PaymentInboxPage({Key? key, PaymentInboxApi? service, String initialStatus = 'pending', String title = '支付事件收件箱'})`，自包含 Material3 页面（仅依赖 `material.dart` 与本 service 的纯逻辑），后续在 `main.dart` / 记账页挂路由即可。
- 筛选 `ChoiceChip`：待处理(pending)/已记录(recorded)/已入账(resolved)/已忽略(ignored)/全部(all)，切换即按 `status` 重新查询；AppBar 刷新按钮 + 下拉刷新（`RefreshIndicator`）。
- 卡片：类型/状态徽标（待处理/已记录/已入账/已忽略 + 「待补金额」「不计收支」）、标题（note 优先→对方/商户→类型文案）、金额（`¥xx` 或「金额待补」）、对方/商户/渠道/发生时间/交易单号/关联交易（`txn_no`、`linked_txn_id`）；操作按钮按状态：
  - 待补金额（`canResolve && awaitingAmount`）：FilledButton「补金额」→ `_AmountInputDialog`（显示标题「补红包金额」或「补金额并入账」、对方与说明；红包按方向显示一个或两个按钮「计入收入」/「确认入账」，非红包仅「确认入账」；本地校验失败只在弹窗内提示「请输入正确的金额（大于 0，最多两位小数）」，**不调用 API**；成功返回分）→ `resolveEvent(id, amountCents: cents)`。
  - 已有金额（`canResolve && !awaitingAmount`）：按钮文案 red_packet/unknown 方向为「补金额」，其余为「确认入账」→ 确认弹窗（展示金额、方向、类型文案；内部划转为「确认记录」并明确「内部划转只记录事件、不计收支」）→ `resolveEvent(id)` 不带金额。
  - `canIgnore`：OutlinedButton「忽略」→ 确认弹窗 → `ignoreEvent(id)`。
  - 已入账/已忽略：TextButton「删除」→ 确认弹窗（提示已入账生成的交易记录会保留）→ `deleteEvent(id)`。
- 单条操作互斥（`_busy` 集合）、`mounted` 检查；操作完成统一 SnackBar（「已补金额 ¥x 并入账」「已入账」「已忽略」「已删除」，失败展示异常中文消息）+ 静默刷新；加载态 CircularProgressIndicator；失败态「加载失败」+ 消息 + 「重试」；空态「收件箱是空的」+ 按当前筛选的解释文案。
- 不做任何直接数据库/本地账本写入：所有记账由服务端 `resolve` 原子完成，页面只读结果。

## 6. 测试与验证

| 命令（工作目录） | 结果 |
| --- | --- |
| Kotlin JVM 单测（`D:\AI AL\lifeos`）：`powershell.exe -NoProfile -ExecutionPolicy Bypass -File app/android/app/build/tmp/run_pay_tests.ps1` | **61 tests, 0 failed**（`OK (61 tests)`）。脚本在 `app/android/app/build/tmp/`（构建产物目录，非源码）：用本机 Gradle 缓存已有的 `kotlin-compiler-embeddable-2.3.20.jar` 编译 `PaymentParser.kt` + `PaymentNotificationListener.kt`（compile-only `android.jar` API 36，jvm-target 17，JDK 17），`kotlinc` 编译测试（JUnit 4.13.2 来自缓存），`java` 运行 `org.junit.runner.JUnitCore`；未下载任何依赖。 |
| `node node_modules/typescript/bin/tsc --noEmit -p server/tsconfig.json`（`D:\AI AL\lifeos`） | **exit 0，无输出**（全项目 0 错误） |
| `node node_modules/tsx/dist/cli.mjs server/scripts/check-payment-events.mts`（`D:\AI AL\lifeos`） | **`===== check-payment-events: 35 passed, 0 failed =====`**，exit 0。临时 SQLite 库 + Fastify `inject`：解析器 CSV kind/红包缺金额/内部划转、识图归一、创建与去重、待补金额 resolve 幂等（重复请求只一笔交易）、红包补金额后才计收入、内部划转不计收支、忽略/删除/已入账保护、owner 隔离、CSV 导入只写事件、老库迁移与重复打开幂等。 |
| `flutter test --no-pub test/payment_inbox_test.dart`（`app/`） | **37 tests, All tests passed!**（13 纯逻辑 + 10 service(MockClient) + 14 widget）。 |
| `flutter analyze --no-pub lib/services/payment_inbox_service.dart lib/pages/payment_inbox_page.dart test/payment_inbox_test.dart` | 0 error / 0 warning；仅 4 条 info：3 条 `deprecated_member_use`（`package:flutter/material.dart` 在本机 Flutter 建议换 `material_ui`，项目既有文件同写法，保持一致）+ 1 条 `unnecessary_underscores` + 1 条 `use_null_aware_elements`（本机 analyze 共报 4 条 info）。 |
| `flutter test --no-pub test/auto_record_guide_test.dart` | 未由本任务重跑（onboarding 负责人的测试）；本任务未触碰 `action_page.dart`/`profile_page.dart`。 |

Kotlin 单测覆盖（`PaymentParserTest.kt`，61 例）：规则版本 `payment-rules-2026.12.21.1`；旧有用例兼容（普通支付、失败/取消/待支付过滤、时间/单号不误当金额、金额格式、去重源、标题/分类）；6 种 kind 判定（退款/还款提现内部划转/红包/红包抵扣不单独成事件/转账收与支/自动续费/普通消费）；优惠券拆分（优惠券、立减、满减、红包抵扣、重叠不重复扣、实付语义不再二次扣减、总额−券、优惠大于总额、券通知不记收入）；红包待补金额（`needsAmount=true, amountCents=0, actualPaidCents=null`，有金额红包、发出红包、收到红包、支付中红包抵扣）；内部划转 `excludeFromLedger=true, direction=unknown, writesTransaction=false`；转账方向与 `writesTransaction/writesTransaction=false` 边界；部分退款按实退金额记收入并保留原交易号 `relatedTxnNo`；自动扣款 `expense` 与优惠；字段长度/负数金额等异常输入。

## 7. 未完成 / 风险 / 已知限制

1. **UI 路由未挂载**：按分工不改 `main.dart`、`profile_page.dart`、`action_page.dart`。`PaymentInboxPage` 已公开可 push；`PaymentInboxService.instance` 可直接使用。挂载示例（由集成的负责人加）：
   ```dart
   Navigator.of(context).push(MaterialPageRoute(builder: (_) => const PaymentInboxPage()));
   ```
   收件箱入口（如记账页角标/「我的」入口）尚未添加，需由主集成负责人接入。
2. **旧版 Dart 自动入账路径未改**：`queue_json` 仍由旧 Dart 代码确认入账；监听器只对「可入账」事件照旧入旧队列并附带 `kind/counterparty` 等字段。旧 Dart 若忽略新字段，普通支付/有金额红包/转账/自动扣款仍按旧逻辑入账（金额已按新规则算好），但 `transactions.kind/counterparty` 只在服务端 resolve 路径写入；红包待补金额与内部划转不进旧队列，因此不会被旧路径误记。后续若把旧队列迁移到服务端 resolve，可统一带上 `kind/counterparty`。
3. **旧队列自动入账不经 `/api/payment-events`**：旧 Dart 路径直接写 `transactions`（未走 `resolvePaymentEvent`），因此「普通支付自动入账」当前不在 `payment_events` 留痕；`payment_events` 只承载待补金额红包、内部划转及 CSV/识图/外部创建的事件。属方案允许的最小改动边界（避免改 `api_client.dart`/旧 Dart 账本页），如需全量事件化留给后续。
4. **识图路径**：`/api/payment-events/recognize-image` 为独立端点，复用现有 `llm` 配置与提示词风格；未把识图结果强塞进旧 `/api/ai/recognize` 路由（该路由由其他负责人并行修改，避免冲突）。若截图入口仍需走旧路由，可调用 `payment-events.ts` 导出的 `normalizePaymentEventRecognition` / `createPaymentEventFromRecognition` 辅助函数。
5. **Kotlin 编译验证方式**：本机没有独立 `kotlinc`，Gradle 离线全量构建依赖缓存不全，故用缓存中的 Kotlin 2.3.20 编译器 + JUnit4 在 JVM 直接编译运行（纯 Kotlin，无 Android 依赖）。`PaymentNotificationListener.kt` 以 `android.jar`（API 36）compile-only 编译通过；真机/CI 仍需 `./gradlew :app:testDebugUnitTest` 与 `flutter build apk` 复验。
6. **内部划转无金额通知**：`parse` 对无金额的内部划转返回 `null`（不产生事件），有金额的才入 `payment_events`（`status=recorded`, `exclude_from_ledger=1`）并经 resolve 保持不计收支；如后续产品要求无金额内部划转也留痕，可放宽为 `needsAmount=true` 的事件，但需同步服务端 `internal_move` 补金额分支（已支持只改事件不生成交易）。
7. **`server/scripts/check-tx-migrate.mts` 失败（需其负责人更新期望列）**：2026-12-20 18:44 实测 `node node_modules/tsx/dist/cli.mjs server/scripts/check-tx-migrate.mts` 为 **1 passed, 5 failed**：该脚本的夹具/期望仍是 v1.6 前的 16 列 `transactions`（新库/旧库/半升级/早期旧库/getDb 真实启动 5 项均报「列应与新 schema 完全一致」不匹配）。原因是本任务按方案给 `transactions` 增加了 `kind/counterparty/related_txn_no` 三列（共享 `schema.sql`/`db/index.ts`），数据保留/`change_seq`/触发器/幂等迁移已由本任务 `check-payment-events.mts` 的半升级库与重开主库用例覆盖通过；该脚本不在本任务写入范围，未改动，需其负责人把期望列更新为 19 列（或在评审中确认可由本模块同步更新）。
8. **`flutter analyze` 的 4 条 info**：均为风格提示（`material.dart` 弃用 info 为全项目既有风格；另外两条不影响功能），未改动以保持与现有代码风格一致。
9. **`PaymentEventView` 字段**：服务端 `toPaymentEventView` 已把 `needs_amount` / `exclude_from_ledger` 转成 JSON 布尔（SQLite 内部仍为 0/1），并补出 `amount = amount_cents === null ? null : amount_cents / 100`；Dart `tryFromJson` 对 `true/false/1/0/"1"/"0"` 与缺失值均容错。
10. **`status=pending` 的语义**：服务端按状态精确查询，`pending` 不含 `recorded`；内部划转（`recorded`）在收件箱页的「已记录」筛选下查看与确认，不在默认「待处理」里出现。若产品希望「待处理」同时列出已记录未处理的内部划转，可把 `listPaymentEvents` 的 `pending` 改为 `status IN ('pending','recorded')` 并使 Dart 假实现与断言同步（当前未改，避免影响已通过的端到端脚本断言）。
