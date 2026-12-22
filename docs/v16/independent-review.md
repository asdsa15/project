# LifeOS v1.6 独立审查（只读审计）

- 审查代理：reviewer（独立于实现代理）；审查时间：2026-12-20 18:43–18:54（Asia/Shanghai）
- 范围：`server/`（迁移、权限隔离、支付事件、模型层、检查脚本）与 `app/`（Flutter 分析/测试日志、支付待补队列文案）
- 约束遵守：未读 `.env`、未安装依赖、未执行 git 写操作、未修改任何产品源码/测试/pubspec；唯一写入为本文件与 `%TEMP%` 下的临时库副本
- 真实库 `server/data/lifeos.db`：审查全程 mtime 保持 `2026-12-20T10:36:31.3695393Z`（size 729088），**零写入**

## 结论速览

| 级别 | 数量 | 说明 |
|---|---|---|
| P0 | 0 | 未发现数据损坏、越权或真实库污染 |
| P1 | 1 | 18:43:55 全量 Flutter 测试 `+703 -21`（price/reports/home_compact 三组失败，lead 已知、其他代理收尾中） |
| P2 | 1 | 支付待补队列两处确认文案与实际入账方向不一致（红包方向 unknown） |
| P3 | 3 | 推断类/低风险项，见下 |

## 一、已验证通过

### 1. 旧库迁移实测（PASS）
- 方法：在 `%TEMP%\lifeos-review-184900` 下复制真实库到临时目录，`DB_PATH=<tmp>\old.db` 驱动 `getDb()`，不触碰真实库。
- `old.db`（真实库 18:35:56 备份，属部分迁移的中间态）迁移：exit 0；`PRAGMA integrity_check` ok、`foreign_key_check` 0 行；既有 `transactions` 2 行、`daily_metrics` 1 行、`wishlist` 2 行保留；补上 `medications` 5 个余药/续方列、`pantry_items.min_qty`、`medication_logs` 表与 2 个索引；第二次运行 exit 0（幂等）。
- 从 `git show HEAD:server/src/db/schema.sql` 重建的真 v1.5 库 `DB_PATH=<tmp>\v15.db` 迁移：exit 0，完整性/外键均通过。
- 对比：全新 v1.6 schema（`fresh.db`）与迁移后的 v1.5 库（`v15.db`）逐表逐列（类型、notnull、默认值）及索引比对 → `TOTAL ISSUES: 0 | fresh tables: 44 migrated tables: 44`。`migrateDailyMetrics` 三态判断在新库/旧库两端均无重复或误改。
- `schema.sql` 新表/新列与 `migrateExtraColumns`、`migrateLlmLayer`、`ensurePriceSchema` 手工比对一致。

### 2. 真实库状态（需重启生效，非缺陷）
- 18:50:57 对真实库的只读副本 `real-snapshot.db` 与全新 schema 比对：10 处差异，全部是 18:36:31 之后才落盘的 `medication_logs` 表（+2 索引）、`medications` 5 列、`pantry_items.min_qty`；另有 1 处与 v1.6 无关的历史差异 `goals.owner_id` notnull（新库 1 / 真实库 0）。
- 结论：真实库仍是 18:36:31 的迁移状态，**下次服务重启会自动补齐**（与 `old.db` 验证过的路径相同）；重启前 v1.6 服药/厨房余量功能在真实库上会缺列。

### 3. 权限与隔离（静态走读全部通过）
- `app.ts:148-181` 全局 `onRequest` 鉴权钩子先于所有业务路由注册；仅 `healthz`、`/api/app/version`、`/` 豁免；query token 仅限 GET `/api/export/ics*` 与 `/dashboard*`。
- `routes/llm-admin.ts` 8 个 `/api/admin/llm/*` 路由全部在首行调用 `assertAdmin`（L29-31，非 admin → 403）；zod 校验请求体。
- `routes/llm-admin.ts` + `lib/llm/registry.ts:388-397`：管理端概览/探活/审计仅返回 `redactUrl(baseUrl)` 与 `maskKey(apiKey)`，错误路径 `redactSecrets`（`layer.ts:120,460,498-500`、`probe.ts:46,87,94`）。
- `routes/persona.ts`：全部以 `req.member.id` 作用域，不接受 owner 参数；记忆撤销/重置仅作用本人。
- `routes/reports.ts`：history/snapshot/trends/generate/monthly 全部传 `req.member`。
- `routes/health.ts`：`assertOwnership` 拒绝与 `req.member.id` 不符的 owner/member 参数；导入/识图/录入均用 `req.member.id`。
- `routes/prices.ts`：全部 `req.member.id`；PATCH/DELETE 均 `WHERE id=? AND owner_id=? AND deleted_at IS NULL`；条码查询按本人历史过滤。
- `routes/medications-v16.ts`：他人药物 → 403、不存在 → 404；take 走事务（旧字段物化、重复打卡幂等、撤销软删并回写镜像）；refill 输入校验与上限保护；`medication_logs` 不走通用资源写入。
- `routes/kitchen-insights.ts`、`routes/asset-insights.ts`：读路径与通用资源相同的可见性加载，写路径 `owner_id=req.member.id`。
- `resources.ts`：新增可写列均为业务字段；`payment_events` 为 `private` + `readonly/writable:false`（只能经专用路由写）；`source_priority`、`linked_txn_id`、`dedup_hash` 等内部列未对通用 PUT 暴露。

### 4. 支付/自动记账（服务端核心逻辑 PASS，静态+脚本）
- `lib/payment-events.ts`：`createPaymentEvent` 去重键含 owner，`INSERT OR IGNORE` + 唯一部分索引兜底；`resolvePaymentEvent` 先按 owner 取事件，`resolved` 幂等返回、`ignored` → 409；入账在 `db.transaction` 内以 `pe-txn:<event.id>` 作交易去重键；`internal_move` 永不写 `transactions`；金额同时支持 `amount`（元）与 `amount_cents`（分）；`ignorePaymentEvent`/`deletePaymentEvent` 幂等且 owner 隔离。
- `routes/payment-events.ts:53` 收件箱默认 `status=pending`（不含 `recorded`），与 `docs/v16/payments.md:74` 一致（文件头注释措辞含糊，仅提示）。
- 客户端契约：`payment_inbox_page.dart:67` 分状态标签调用列表，`listInbox` 默认 pending；补金额弹窗返回分，经 `resolveEvent(id, amountCents:)` 提交，与服务端解析一致。

### 5. 构建与检查脚本
- `cd server; npx tsc --noEmit` → exit 0，无输出。
- `cd app; flutter analyze --no-pub` → `134 issues found ... No issues that need action`（全部 info，0 error/warning）。
- 检查脚本（均先确认使用 `os.tmpdir` 临时库；真实库 mtime 前后不变）：

| 脚本 | 结果 |
|---|---|
| `check-asset-insights.mts` | 70 passed, 0 failed |
| `check-health.mts` | 36 passed, 0 failed |
| `check-kitchen-insights.mts` | 41 passed, 0 failed |
| `check-llm-layer.mts` | 23 passed, 0 failed |
| `check-payment-events.mts` | 35 passed, 0 failed |
| `check-persona.mts` | 35 passed, 0 failed |
| `check-prices.mts` | 24 passed, 0 failed |
| `check-reports.mts` | 45 passed, 0 failed |
| `check-medication-insights.mts`（审查期间补跑） | 52 passed, 0 failed |

- 其余 18 个 `check-*.mts` 均使用临时目录/`DB_PATH`（`check-briefing.mts` 未含 `DB_PATH` 字样但使用临时目录）；其中 `check-ai.mts` 由 lead 运行 40/40，审查未重复运行。

## 二、发现

### P1-1（已知、收尾中）全量 Flutter 测试 21 项失败（18:43:55 日志）
- 证据：`flutter-full-test.log` 末尾 `+703 -21: Some tests failed.`
  - `test/price_tracking_test.dart` 6 项：如 L156 `Expected: 209.0 Actual: 219.0`、L483 期望 `PriceApiException 401` 实得 `502`、L697 `条码 6901234567890` 找到 2 个、L757/L1011 等。
  - `test/reports_v16_test.dart` 8 项：`生成失败…` 找到 2 个（L898 期待 1 个）、快照空态/历史 key、`¥3,000`/`¥2,000` 各找到 2 个等。
  - `test/home_compact_test.dart` 7 项：全部为 `_pumpWithWeather`/`_pumpOffline` 的 `pumpAndSettle timed out`（`home_compact_test.dart:382/389`）。
- 根因定位状态：**未最终证实**（文件正被并行修改，`price_service.dart`、`app_state.dart`、`price_tracking_test.dart` 在 18:45 前后仍有改动，18:53:03 已出现新一轮 `dart` 进程）。线索：
  - `home_compact_test.dart` 的 `setUp` 只调用 `WeatherService.instance.clearCache()`，未设置 `SharedPreferences.setMockInitialValues` / `WeatherService.debugConfigLoader`；而 `weather_service.dart:469` `_loadServerConfig()` 会取 `SharedPreferences.getInstance()`（异常被 L474 catch 吞掉返回 null）。若该调用在测试环境挂起或导致降级路径永不结束，`home_view` 的天气加载态（循环动画）会让 `pumpAndSettle` 永不收敛。属**推断**，需跑单测确认。
- 处置建议：等并行修改落盘后由 lead 跑单测看是否仍存在；修产品或修测试环境（补 mock prefs / debugConfigLoader），不要仅为通过而放宽断言。

### P2-1 支付待补队列确认文案与实际入账方向不一致（红包方向 unknown）
- 位置：`app/lib/pages/payment_inbox_page.dart:145`（外层确认弹窗）与 `:535`（补金额说明）；
  可对照 `_AmountInputDialog._isIncome`（同文件 `:504-506`）已按「红包非支出即收入」处理，以及服务端 `server/src/lib/payment-events.ts:586`（`red_packet` 且 direction ≠ expense → `income`）。
- 问题：若红包事件 `direction == 'unknown'` 且已知金额（跳过补金额弹窗直接进外层确认），确认弹窗会显示「将按 ¥X 记为**支出**（红包）」；补金额说明也会写「补全后会按**支出**生成账目」。用户确认后服务端实际生成 `type=income` 的交易。账本结果正确，但确认文案与结果相反，属真实的 UI 逻辑缺陷。
- 建议：两处改为与服务端/`_isIncome` 一致的判断（`kind == 'red_packet' ? direction != 'expense' : (direction == 'income' || kind == 'refund')`），或抽出共用 helper 并补一测。

### P3 / 推断（低风险，未单独复现）
1. **补齐识别结果后去重键过期**：`lib/payment-events.ts:731-753` `fillPaymentEventFromRecognition` 更新 kind/amount/merchant 等字段但不重算 `dedup_hash`；`createPaymentEventFromRecognition:765-778` 不传 `dedup_key`。同一截图/通知再次识图（且 `occurred_at` 由模型取当前时间、每次不同）可能生成重复的 pending 事件。不会自动重复入账（仍需人工确认），但收件箱会出现重复条目。建议回填后重算去重键，识图默认带稳定 `dedup_key`（如图片 sha256）。
2. **金额输入数字分支未限制小数位**：`lib/payment-events.ts:338-344` 字符串分支限制 1–2 位小数，数字分支直接 `Math.round(n*100)`，`12.345` 会被静默记为 `12.35`。前端只传整数分，当前仅影响直接调 API 的客户端；建议与服务端提示保持一致。
3. **`PATCH /api/prices/items/:id` 统一 catch 返回原始 `err.message`**（`routes/prices.ts` PATCH 处理段）：SQLite 约束错误文本会透传给客户端，信息泄露级别低；建议只回 `patch_failed` 固定文案。
4. **（设计确认，非缺陷）** 事件软删后 `payment_events` 去重部分索引不再命中：同一原始通知再次进入会新建事件（新 `pe-txn:<新事件id>`），若旧事件已入账则产生第二笔交易。当前设计为「删事件不删交易」，建议产品明确该边界；`check-payment-events` 覆盖的是重复 resolve 幂等，不覆盖此路径。

## 三、未覆盖 / 限制
- 支付事件未做额外黑盒 HTTP 攻击测试；上述服务端支付结论基于逐行代码走读 + `check-payment-events.mts` 35 项通过。
- 模型层未重跑 `check-ai.mts`、`check-ai-data.mts`、`check-ai-settings.mts`、`check-ai-plan.mts`；lead 报告 `check-ai` 40/40。
- 未测试 `CaptureHealth` / `NativeBridge`（Kotlin）静态审查：本轮时间不足，未给结论。
- 18:43:55 之后的 Flutter 文件改动未纳入本轮；`price_tracking_test.dart` 等失败项可能已被并行代理修复，以 lead 最终全量测试为准。
- 其余 18 个 `check-*.mts` 未逐一运行（`check-reports.mts` 等已跑项见上表）。
