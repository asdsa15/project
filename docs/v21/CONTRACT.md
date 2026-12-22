# LifeOS v2.1 优化实施契约（P0-A～P1-C）

依据：[LifeOS 优化总方案（合并版）](../../../docs/01-当前方案/LifeOS-优化总方案-合并版.md) §3–§9 与 §11。
基线：Android 2.0.0+19 / 服务端 2.0.0；目标：Android 2.1.0+20 / 服务端 2.1.0。
范围：P0-A 基线/账号/待发保护、P0-B 弱网与请求策略、P0-C 首屏/刷新/本地反馈、P0-D 聊天增量、P1-A 合并拉取、P1-B 本地一致性与保存、P1-C 架构与出包。P2/P3 保留项不进入本版。

## 1. 服务端接口增量

### 1.1 实例标识与能力宣告
- `server_meta` 表（`key TEXT PRIMARY KEY, value TEXT`）持久化 `instance`（UUID）与 `generation`（整数，初始 1）；`src/db/index.ts` 的 `migrateServerMeta` 保证旧库幂等补齐，导出 `getServerInstanceId()` / `getServerGeneration()`。
- `GET /api/me` 在原有 `member` 外追加：`server_time`、`instance`、`generation`、`capabilities: { sync_pull: 1 }`、`perm_versions: { trips }`。旧客户端忽略新增字段。
- `GET /healthz` 追加 `instance`、`generation`。

### 1.2 请求编号与耗时
- Fastify `genReqId` 接受合法的 `x-request-id`（1–80 字符 `[A-Za-z0-9_.:-]`），否则生成 UUID。所有响应带 `x-request-id`、`x-server-time`、`x-processing-ms`。
- 客户端每次逻辑请求生成请求编号并原样重试；批量接口在响应 `timings_ms` 中返回 `total` / `sql`。

### 1.3 `POST /api/sync/pull`（只读批量拉取）
请求：`{ protocol: 1, client?, instance?, perm_versions?: {trips}, priority?: string[], want_members?, want_briefing?, rebuild?: string[], resources: [{resource, after_seq? | cursor?}] }`（资源名必须在既有白名单内，不重复，≤64 项）。
响应：`{ protocol, request_id, server_time, instance, generation, member, perm_versions, instance_changed, timings_ms, members, briefing, results }`。
- 每项：`resource, status, rows, has_more, next_cursor, next_seq, upper_bound, perm_changed, error?`。
- `status`：`ok`（有行）/`unchanged`（无变化）/`rebuild_required`（实例变化、显式 rebuild、`after_seq > H`、游标绑定失效、trips 权限版本变化且带游标）/`deferred`（预算不足，保留旧水位稍后重试）/`too_large`（单行超出 512 KiB，改用单资源接口）/`forbidden`（未知资源名）/`error`（单资源失败，不影响其他资源）。
- 一致上界 `H`：每个请求取一次 `sync_counter`；查询限定 `change_seq > after_seq AND change_seq <= H`。续页游标 `p1.` 绑定 `resource / instance / member / permVersion / H / lastSeq+主键`。
- 预算：单资源 500 行、整包 1000 行、序列化 UTF-8 ≤ 512 KiB；`members`、`briefing` 先计入预算。`briefing` 只读已有结果，绝不触发生成。
- 客户端仅在 `has_more == false` 时提交 `next_seq`（=H）为新水位；`has_more == true` 时只保存 `next_cursor` 并继续请求，完整成功后才推进水位。

## 2. 客户端网络基础层

- `api_request_policy.dart`：`ApiRequestKind {read, write, diagnostic, chat, payment, fileUpload, ai, stream}`；默认 `diagnostic` 6 秒单次、`read` 20 秒总预算且仅对临时网络错误与 502/503/504 在预算内重试一次、429 按 `Retry-After` 且仅在预算内重试一次；写/聊天/支付/上传/AI 不自动重放；显式 `timeout` 视为总预算。
- `api_client.dart`：每次逻辑请求带 `X-Request-Id`，重试复用编号；同账号同路径的在途 GET 去重（不缓存结果）；ETag 缓存与既有方法签名不变；`ApiException.retryAfter` 暴露 429 建议等待时长。
- `api_metrics.dart`：`ApiMetrics.instance` 保留最近 200 条请求模板/编号/重试/字节/状态/耗时，本地不上传，不记录密钥、正文、查询值、成员姓名、位置或消息。
- `connection_probe.dart`：`ConnectionProbe.probe(url, timeout: 6s)` 使用临时客户端，仅请求本人输入地址的 `/healthz`（及缺失版本时的 `/api/app/version`），不带 API Key，不跟随重定向，不写配置/游标/队列/SSE。
- `outbox.dart`：同一轮共享一次补发结果（单飞）；执行期间新入队的条目自动补跑一轮；同一轮网络失败条目只尝试一次；按实体保序。

## 3. 账号作用域与本地数据

- `account_scope.dart`：作用域键 `归一化入口|实例标识|成员ID`（缺实例用 `noinstance` 占位）；prefs key 为 `acct_<scopeId>::<原key>`；旧全局 key 在归属明确时迁入当前分区，有歧义或目标分区已有数据时封存（`sealed_legacy_*` + 索引 + 可恢复），不直接删除。`ScopedPrefs` 在未确认作用域时退回原始 key。
- `sync_toggles.dart`：本机离线开关（默认全开，可单独关闭回退旧路径）：`toggle_network_policy_v1`、`toggle_sync_scheduler_v1`、`toggle_chat_incremental_v1`、`toggle_batch_pull_v1`、`toggle_local_delta_v1`。
- `local_db.dart`（schema v2）：`transactions / family_messages / trips` 增加 `account_scope`（复合主键 `(account_scope, id)`），新增 `resource_sync_state`（水位/权限版本/提交版本）、`local_tombstones`（显式墓碑）。
  - `applyResourceDelta` 单事务应用 upsert、墓碑与水位并递增 `commit_version`；增量（`replace: false`）禁止按缺失删除；仅完整同范围快照（`replace: true`）按缺失软删并记墓碑。
  - `applyResourceDelta` 过后的 `(scope, resource)` 标记为 delta 主来源，旧镜像 `sync*` 写入自动跳过；镜像携带 `observedCommitVersion` 与当前不一致时跳过，防止旧镜像晚到覆盖新事务。
  - `resetResourceState` 只清水位；缺失水位不当成空列表。

## 4. 纯逻辑模块

- `chat_delta.dart`：`applyMessageDelta` 按 ID 与 `change_seq`/版本合并新增、编辑、置顶、软删除；删除墓碑不被更旧活跃回包复活；本地待发/失败气泡受保护；空增量/过期回包 `changed=false`（不重排、不写盘、不通知）。
- `sync_scheduler.dart`：按资源去重、执行中再次请求自动补拉（有上限）、后台并发上限保留一个名额给用户动作、按优先级出队无批次栅栏、代次变化后旧任务标记 stale。

## 5. 版本与验收
- 版本对齐：`python deploy/versions.py --check` / `npx tsx scripts/check-version-align.mts`。
- 服务端：`npx tsc --noEmit`、`npm test`、`check-sync.mts`、`check-sync-pull.mts`、`verify.ts`。
- 客户端：`flutter analyze --no-pub`（0 error / 0 warning）、`flutter test --no-pub`、定向新测试。
- 详细结果见 [release/2.1.0/部署与验收.md](../../release/2.1.0/部署与验收.md)（发布时生成）。
