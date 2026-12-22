# v1.6 模型抽象层与无痕更换（F）

> 目标：把"用哪个模型/哪家端点/哪把 key"从业务代码里彻底抽离。业务只声明 `feature` 与所需能力；
> 管理员通过运行时配置在 `main / cheap / vision / ...` 等 profile 之间热切换、灰度、影子与一键回滚，
> 全程不改 Flutter、不改提示词语义、不改业务输出结构、不重启进程。

## 1. 结构

| 文件 | 职责 |
| --- | --- |
| `server/src/lib/llm/types.ts` | 公共类型：`ChatMessage`、`LlmUsage`、`LlmResult`、`LlmStreamChunk`、`LlmCapabilities`、`LlmProfile`、`LlmRuntimeState`、`LlmAuditRecord`… |
| `server/src/lib/llm/registry.ts` | 解析 env → `Map<profileId, LlmProfile>`（`LLM_PROFILES`、`LLM_PROFILE_<ID>_*`、旧 `LLM_*`）；能力默认值、feature 别名表、feature 名/ID 校验、脱敏工具 `maskKey` |
| `server/src/lib/llm/providers/openai-compatible.ts` | 唯一的上游适配器（OpenAI 兼容 `/chat/completions`）：非流式、SSE 流式、tool_calls、`reasoning_content`、JSON 模式、错误清洗。**不引入新依赖**，直接 `fetch` |
| `server/src/lib/llm/router.ts` | 选择候选链 `selectLlmCandidates`、能力裁剪、降级执行、影子调用、`chatCompletion / chatCompletionStream`、`describeLlmRoute`、`getFeatureContextBudget` |
| `server/src/lib/llm/layer.ts` | 运行时层：env 初始值 + DB 覆盖加载、热更新补丁校验、回滚/灰度提升、probe 结果写回、审计写入/查询、落库与 `reloadLlmLayer` |
| `server/src/lib/llm/probe.ts` | 连通性探测 + 可选四类能力探测（tools / vision / jsonMode / stream），错误脱敏 |
| `server/src/lib/llm/redact.ts` | 统一的密钥/Authorization 脱敏（错误文本、审计、probe 结果、overview 共用） |
| `server/src/lib/llm/store.ts` | `DbLlmStateStore`（`llm_runtime_state` / `llm_call_audit`）与 `MemoryLlmStateStore`（降级/测试） |
| `server/src/lib/llm/json.ts` | `extractJsonObject`（从 ```json 围栏或混合文本中提取 JSON 对象） |
| `server/src/lib/llm/index.ts` | 模块出口 |
| `server/src/lib/llm.ts` | **兼容门面**：保留旧导出（`isLlmConfigured / chatCompletion / chatCompletionStream / extractJsonObject` 及全部类型），并转出新运行时 API（`getLegacyMainProfileOrNull / getPrimaryServerProfileOrNull / getLlmLayer / reloadLlmLayer / updateLlmRuntime / rollbackLlmRuntime / promoteGray / probeLlmProfile / getLlmOverview / listLlmAudit / describeLlmRoute / getFeatureContextBudget …`） |
| `server/src/lib/ai-credentials.ts` | 成员 BYOK 解析：`resolveLlmConfig / resolveMemberLlmOverride`（成员个人 key 优先，缺省 baseUrl/model 由服务端主 profile 补齐；服务端全禁用时成员自己的 key 仍可用） |
| `server/src/routes/llm-admin.ts` | 管理 API（仅 admin），见 §6 |
| `server/src/routes/ai.ts` | 业务接线：chat / plan / 报告 / 识图等经 `meteredCompletion → chatCompletion(Stream)` 走抽象层；透传 `feature`、`promptVersion`、`ownerId: req.member.id`、`memberOverride`、`contextBudget`；人设能力开关默认值回退 |
| `server/src/db/index.ts` | `migrateLlmLayer(db)`：`llm_runtime_state`（id=1 单行快照）、`llm_call_audit`（调用审计，含 feature / profile / prompt_version / attempts / shadow 等） |
| `server/src/config.ts` | 读取 `LLM_PROFILES / FEATURE_MODEL_MAP / LLM_SHADOW_MAP / LLM_GRAY_MAP / LLM_FALLBACK_ORDER / LLM_PROMPT_VERSION / LLM_PROMPT_VERSIONS / LLM_STATE_PERSIST` 等（细项 `LLM_PROFILE_<ID>_*` 由 registry 读 `process.env`） |
| `server/scripts/check-llm-layer.mts` | 自验证脚本（本地 mock HTTP 上游 + 临时 SQLite，不读 `.env`、不依赖真实 key） |

兼容性：`lib/llm.ts` 的旧签名不变。业务调用方（`recognize / media / briefing / weekly / kitchen / ai-settings` 测试）无需修改即可继续工作，只是自动获得路由/降级/审计能力。

## 2. Profile 配置

```dotenv
# 旧主模型 env 完全兼容；未设置 LLM_PROFILES 时旧三元组自动注册为 main
LLM_BASE_URL=https://api.example.com/v1
LLM_API_KEY=sk-...
LLM_MODEL=main-model

# 可选：多 profile；main 缺省沿用上面的旧 LLM_*，也可用 LLM_PROFILE_MAIN_* 覆盖
LLM_PROFILES=main,cheap,vision
LLM_PROFILE_CHEAP_BASE_URL=https://api.example.com/v1
LLM_PROFILE_CHEAP_API_KEY=sk-...
LLM_PROFILE_CHEAP_MODEL=cheap-model
# 能力声明（省略=支持；0/false/off=不支持）
LLM_PROFILE_CHEAP_TOOLS=0
LLM_PROFILE_CHEAP_VISION=0
LLM_PROFILE_CHEAP_JSON_MODE=1
LLM_PROFILE_CHEAP_STREAM=1
LLM_PROFILE_CHEAP_MAX_CONTEXT=32000
```

- profile id 统一小写去空白、去重；`member-byok`、`custom-credentials` 为保留虚拟 id，不会被注册，也不能被管理员路由指向。
- 一个 profile 只有 `baseUrl + apiKey + model` 齐全才算 `configured`；缺项的仍在注册表/overview 里可见，但不会被选为候选。
- 默认能力：`{ tools:true, vision:true, jsonMode:true, stream:true, maxContext:128000 }`。
- 旧主模型行为不变：仅设置旧三元组时 `chat → main`，流式/非流式/识图/JSON 全部照旧。
- BYOK 优先级：**成员个人 key > 服务端 profile**；成员只存 `api_key` 时复用服务端主 profile（`getLegacyMainProfile`）的 baseUrl/model；成员自带 base_url/model 时完全直连。服务端 profile 全部被禁用时，成员自己的 key 仍可用（`isLlmConfigured()` 只反映服务端 profile 可用性）。成员 BYOK 调用绕过服务端路由/降级/影子，`profileId` 记为 `member-byok`，`source=member-byok`；显式传入 `credentials`（设置页"测试连接"等）同理，`profileId=custom-credentials`、`source=custom-credentials`。

## 3. 能力矩阵

声明能力（env）与 probe 能力（管理端探测后缓存）取 **AND** 得到有效能力 `getEffectiveCapabilities`；声明为 false 的永远 false，声明支持但探测失败的也会收紧为 false。

| 能力 | 调用期行为 |
| --- | --- |
| `tools` | 不支持时自动从上游请求体剔除 `tools/tool_choice`，结果 `degraded` 含 `"tools"`，不切换 profile |
| `jsonMode` | 不支持时剔除 `response_format`，但仍对输出做 JSON 校验（除非调用方显式 `validateJson:false`）；输出不是有效 JSON 对象则自动降级到下一候选（通常是支持 jsonMode 的 profile） |
| `stream` | 不支持时以非流式请求上游，再把完整内容作为**单帧** `delta` 交付，并带上游 `usage`；不切换 profile |
| `vision` | 消息含图片且 profile 无 `vision` → 跳过该候选（attempt 记失败原因"视觉"）；所有候选都不支持时报"没有支持视觉（vision）的可用 LLM profile"并写失败审计 |
| `maxContext` | 估算 prompt token 超过上限 → 跳过该候选；估算规则：非 ASCII 约 1.2 token/字，图片按 1200 token/张，估算函数 `estimateMessagesTokens` |

## 4. Feature 路由

- 调用方传 `feature`；未传时 `inferFeature`：显式 credentials → `test`；含图片 → `vision`；`jsonMode` → `report`；其余 `chat`。`routes/ai.ts` 显式传 `chat / plan / report / vision / summary / briefing / weekly / monthly / kitchen-match / form-image / payment-image / course-image / recognize` 等。
- `FEATURE_MODEL_MAP=chat:main,report:main,vision:vision,plan:main`（`default` 可选）；指向未注册 profile 的条目启动/重载时忽略并告警。
- 别名（`FEATURE_ALIASES`，见 `registry.ts`）：`form-image / payment-image / course-image → recognize → vision`，`weekly / monthly / briefing → report → summary`，`kitchen-match → summary → report`。未显式配置的 feature 按 自身 → 别名链 → `default` 查找路由；仍没有则 `main`。
- 候选链顺序：路由首选（灰度命中时替换首选）→ 原路由 → 该 feature 的 `fallbacks` → 全局 `fallback_order` → `main` → 其余已配置且未禁用的 profile（注册顺序，确定性）。只保留 `configured && !disabled` 的候选。
- 每次尝试都按候选顺序；失败（HTTP 4xx/5xx、超时、网络、JSON 校验失败）自动换下一个。**流式已向调用方输出任何增量后中断**则抛"流式输出中断"错误，绝不把其它 profile 的内容拼进来。
- `fallbackUsed`：实际使用的 profile 不是本次首选，或非灰度场景下路由指定的 profile 被禁用/未配置而被迫绕过时为 `true`；灰度命中属预期切流，不算降级。
- 每次调用结果都带 `profileId / requestedProfileId / model / feature / promptVersion / fallbackUsed / attempts / degraded / usage / elapsedMs`，并写一条审计；流式终帧带 `profileId / promptVersion / feature / usage` 等元信息。

## 5. 无痕切换：热更、灰度、影子、回滚、落库

- **内存热更**：管理 API 修改当前层的 `state`（routes / fallbacks / fallbackOrder / disabledProfiles / gray / shadow / probes），下一次调用立即生效，无需重启、无需重启服务。
- **灰度** `gray[feature] = { profile, percent }`：按 `Math.random()*100 < percent` 命中，命中后首选为灰度 profile，失败仍按链降级；`percent:100` 全量、`percent:0` 等价关闭（保留配置）；`POST /gray/promote { percent:100 }` 全量、`{ percent:null }` 下线灰度。
- **影子** `shadow[feature] = profile`：主调用不变；影子以非流式并行发起，只写审计（`shadow=true, shadowOf=<主 profile>, source=shadow`），失败不影响主结果、不外抛。成员 BYOK/显式 credentials/`skipShadow` 的调用不产生影子。测试/退出前可 `await flushShadowTasks()`。
- **回滚** `POST /rollback`：带 `feature` → 该 feature（含别名键）路由切到 `to_profile`（缺省 `main`），并清掉它的 gray/shadow/fallbacks；不带 `feature` → 所有 routes/gray/shadow/fallbacks/fallbackOrder/disabled 清空，回到默认 `main`（profile 定义仍在，可随时再切回）。
- **持久化**：默认 `LLM_STATE_PERSIST=1`。state 快照写 `llm_runtime_state(id=1, state_json, updated_at)`；重启/`reloadLlmLayer()` 优先从 DB 恢复并用当前 env 重新解析 profile、裁剪失效引用。DB 写失败不阻止内存生效，`overview.persistence.last_save_ok=false` 反映最近一次保存结果。`LLM_STATE_PERSIST=0` 用内存 store，每次重启回到 env 初始值（适合演练/测试）。
- **初始值**：env `FEATURE_MODEL_MAP / LLM_SHADOW_MAP (chat:candidate) / LLM_GRAY_MAP (chat:candidate:10) / LLM_FALLBACK_ORDER / LLM_PROMPT_VERSION(S)` 只在无 DB 快照时作为初始状态；`overview.env_defaults` 始终保留 env 原始值便于对照。
- **提示词版本**：`LLM_PROMPT_VERSIONS=chat:chat-v1,report:report-v1`（按 feature/别名查找）→ `LLM_PROMPT_VERSION` 默认（缺省 `v1.6`）→ 调用方显式 `promptVersion` 最优先。每次调用（含影子/直连/失败）都把 `promptVersion + profileId + feature + ownerId` 写入审计。
- **审计**：`llm_call_audit` 表 + 进程内环形缓冲（DB 不可用时查询回退内存）。字段含 `feature / promptVersion / profileId / requestedProfileId / model / stream / ok / fallbackUsed / shadow / shadowOf / source / elapsedMs / ownerId / usage / degraded / attempts / error / createdAt`。**审计不记录 messages、不记录 prompt 正文、不记录 key**，仅记录模型/版本/路由决策元数据；错误文本与 attempts 统一脱敏。

## 6. 管理 API（全部仅 admin；成员 403、匿名 401）

前缀 `/api/admin/llm`，鉴权沿用现有 `x-api-key`。成功更新返回 `{ ok:true, overview }`；非法请求 400（错误码如 `invalid_body / unknown_profile / invalid_routes`），且**被拒绝的更新不改变内存状态与 version**。

| 方法 | 路径 | 请求体 | 说明 |
| --- | --- | --- | --- |
| GET | `/overview` | — | 脱敏后的 profiles（声明/有效能力、probe、`key_masked` 仅末 4 位、`base_url`、`from_legacy`、`enabled`）、routes、fallbacks、fallback_order、disabled_profiles、gray、shadow、features 列表（profileId/chain/promptVersion/known）、`prompt_version`、`env_defaults`、`persistence`、`audit` 缓冲信息。**永不返回 apiKey** |
| POST | `/probe` | `{ profile_id?, capabilities?: boolean, timeout_ms?: 500..30000 }` | 不传 `profile_id` 探测全部；始终做连通性探测并把 `reachable/latency_ms/model/error` 写回 `probes`；`capabilities:true` 额外顺序探测 tools/jsonMode/vision/stream（最多 4 个额外上游请求，可能产生费用），结果与声明 AND 后影响后续路由；`error` 中出现的 key 被替换为 `sk-***` / `[REDACTED]` |
| PUT | `/routes` | `{ routes?: {feature: profile\|null}, fallback_order?: string[], fallbacks?: {feature: string[]\|null}, disabled_profiles?: string[] }` | 提供任意子集合并式更新；`null` 删除某键；不允许携带 gray/shadow（400，请用 `/gray`）；空 body 400 |
| PUT | `/gray` | `{ gray?: {feature: {profile, percent 0..100}\|null}, shadow?: {feature: profile\|null} }` | 更新灰度/影子；`null` 清除；不允许携带 routes 等 |
| PUT | `/runtime` | 上述两类的并集 | 一次更新全部运行时字段 |
| POST | `/gray/promote` | `{ feature, percent: 0..100 \| null }` | 调整灰度比例；`null` 下线该 feature 灰度 |
| POST | `/rollback` | `{ feature?, to_profile? }` | 单 feature 或全量回滚（见 §5） |
| GET | `/audit` | query `limit`（1..500，默认 50）、`feature?` | `{ count, limit, records }`，按时间倒序（DB 优先，空则内存缓冲） |

示例：

```bash
# 新增一个便宜的 profile 并把 chat 灰度 10% 切过去（env 里先配好 cheap 的 BASE_URL/API_KEY/MODEL）
curl -X PUT http://127.0.0.1:PORT/api/admin/llm/gray -H "x-api-key: $ADMIN_KEY" -H 'content-type: application/json' \
  -d '{"gray":{"chat":{"profile":"cheap","percent":10}}}'
# 观察无异常后全量
curl -X POST http://127.0.0.1:PORT/api/admin/llm/gray/promote -H "x-api-key: $ADMIN_KEY" -H 'content-type: application/json' \
  -d '{"feature":"chat","percent":100}'
# 回滚 chat → main（清该 feature 灰度/影子/额外降级，无需重启）
curl -X POST http://127.0.0.1:PORT/api/admin/llm/rollback -H "x-api-key: $ADMIN_KEY" -H 'content-type: application/json' \
  -d '{"feature":"chat"}'
# 探活 + 能力探测（只返回脱敏结果）
curl -X POST http://127.0.0.1:PORT/api/admin/llm/probe -H "x-api-key: $ADMIN_KEY" -H 'content-type: application/json' \
  -d '{"capabilities":true}'
```

### 密钥脱敏

- `overview / probe / audit / 更新响应` 均不出现明文 key：profile 仅 `key_masked`（`****` + 末 4 位）；错误文本、attempts.error、probe.error 经 `redactSecrets` 去掉所涉 profile key 与 `Bearer …`，上游把 key 原样回显在 401 错误体里的场景也被替换（自验证脚本用 mock `broken` profile 回显 key 专门验证）。
- key 永不写日志（模块内仅有非敏感告警，且 `NODE_ENV=test`/`LOG_LEVEL=error` 时静默）；`.env` 不读取、不打印。

## 7. 业务接线（`routes/ai.ts`）

- chat / plan：`memberOverride = resolveMemberLlmOverride(db, req.member.id)`，传入 `AssistantTurnInput`；`runAssistantTurn` 内所有上游调用经 `deps.complete → meteredCompletion → chatCompletion(Stream)`，透传 `feature: 'chat' | 'plan'`、`promptVersion`、`ownerId`、`memberOverride`、`tools/toolChoice`、`signal/timeoutMs`；历史窗口用 `getFeatureContextBudget(feature)` 按首选 profile 的 `maxContext` 计算 `maxMessages/charBudget`。
- 报告/周报/月报/简报/摘要/识图等：`meteredCompletion` 调用方传各自 `feature`（`report / weekly / monthly / briefing / summary / vision / recognize / form-image …`），自动命中路由与降级。
- 识图路由 `vision`（别名 `recognize` 等）；生成类走 `report`。
- 人设能力开关：chat/plan 的 `web_search / use_personal_data` 改为 `optional()`，缺省按 `getMemberCapabilities(db, memberId)`（默认均 true）；`AssistantTurnInput.memberId` 透传，供人设/记忆代理按成员懒加载并追加硬边界块。人设提示词与输出样式未改。
- `isLlmConfigured()` 语义：至少有一个服务端 profile 已配置完整且未被禁用。

## 8. 测试与验收

自验证脚本 `server/scripts/check-llm-layer.mts`：不读 `.env`、不需要外部网络；启动本地 mock OpenAI 兼容上游（main / cheap / vision / candidate / broken / alt，带失败模式与 key 回显陷阱）+ 临时 SQLite（`DB_PATH` 指向系统临时目录，结束删除），用 Fastify `inject` 走真实路由与鉴权。覆盖：注册表解析、旧 env 兼容、能力矩阵（声明∩probe）、tools/jsonMode/stream/maxContext/vision 裁剪与降级、feature 映射与别名回退、影子流量（成功/失败均不拖累主调用）、非流式/流式失败自动降级、流式中断不串流、灰度 0/100/提升、回滚、禁用 profile、热更落库与 `reloadLlmLayer` 恢复、非法更新 400 且状态不变、非 admin 403/匿名 401、overview 全量脱敏、probe 写回能力与 401 脱敏、成员 BYOK 优先（含服务端全禁用仍可用）、显式 credentials 直连 `custom-credentials`、门面兼容、`POST /api/ai/chat` 端到端（BYOK → 审计 ownerId/feature/profile_id/prompt_version）。

运行方式（避免 tsx 在受限环境 EPERM：用 tsc 编到临时目录再 node；目录 `server/.check-llm/` 用完删除，不入库）：

```powershell
cd server
npx tsc --outDir .check-llm --rootDir . --target ES2022 --module NodeNext --moduleResolution NodeNext --skipLibCheck --esModuleInterop --allowSyntheticDefaultImports --resolveJsonModule scripts/check-llm-layer.mts
Copy-Item src/db/schema.sql .check-llm/src/db/schema.sql -Force
node .check-llm/scripts/check-llm-layer.mjs
Remove-Item -Recurse -Force .check-llm
```

本次交付实测结果：

- `node .check-llm/scripts/check-llm-layer.mjs` → 退出码 0，**通过 23 项，失败 0 项**，末行 "LLM 抽象层验收全部通过 ✔"。
- `npx tsc --noEmit -p server/tsconfig.json`（仓库根执行）→ 退出码 0，0 错误。

## 9. 已知边界与未尽事项

- 管理端仅提供 API，未做 Flutter/Web 管理界面（本任务写入范围禁止改 Flutter）。
- 能力 probe 会实际发上游请求（最多 1 次连通性 + 4 次能力），对收费端点请在低峰手动触发；探测失败只会把有效能力收紧为 false，不会自动恢复，需要再次 `capabilities:true` 探测。
- `jsonMode` 不支持的 profile：仍要求输出可解析为 JSON，否则降级——这是有意设计（调用方声明 `jsonMode:true` 即期待 JSON 对象）；若某调用方希望"宽松纯文本"，应传 `validateJson:false` 或不传 `jsonMode`。
- token 估算为启发式（CJK 1.2 token/字、ASCII 约 1 token/3 字、图片 1200/张），不调用 tokenizer；极端长度边界可能有一到两成误差。
- 运行时状态为**单进程内存 + 单行 DB 快照**：多实例部署时各实例热更为各自内存，DB 仅保证重启后恢复（最后写入者生效）；本产品单机家庭部署场景足够。
- DB 不可用/落库失败时热更仍生效但仅存活到重启（`overview.persistence.last_save_ok=false` 可观测）；`LLM_STATE_PERSIST=0` 时为纯内存模式。
- 审计仅记录调用元数据（不落 prompt 正文/回复正文），DB 增长依赖现有备份/清理策略，本次未新增自动清理任务。
- 影子调用固定非流式且会消耗一份上游额度；不需要时务必 `shadow[feature]=null` 清除。
