# v1.6 证件 / 保单保险箱：字段级加密 + 查看审计 +（现状说明的）生物识别

> 对应《LifeOS-全项目对照开源总方案》§3.4 与批次 0.7。本文记录的是**已经落地的实现**、它的威胁边界、实测结果与真机待验清单。
> 一句话结论：**证件号、保单号、安全备注在服务端落库前用 AES-256-GCM 加密，列表只返回脱敏号码；查看明文是独立动作（`POST .../reveal`），必须显式确认并写入审计；未配置密钥时一律 503，不明文回退。App 端目前是「页面内二次确认 + 30 秒自动隐藏」，系统生物识别（local_auth）尚未接入，不是端到端零知识加密。**

## 1. 文件清单

| 层 | 文件（仓库相对路径） | 说明 |
|---|---|---|
| 服务端密码 | `server/src/lib/vault-crypto.ts` | 密钥加载/派生、AES-256-GCM 封装、AAD 绑定、解密与 key id 轮换识别 |
| 服务端领域 | `server/src/lib/sensitive-docs.ts` | 独立建表/迁移、校验、CRUD、脱敏视图、reveal、审计、到期计算 |
| 服务端路由 | `server/src/routes/sensitive-docs.ts` | `/api/sensitive-docs*` 路由、鉴权与 owner 隔离、`Cache-Control: no-store` |
| 路由注册 | `server/src/app.ts` | 在 `registerPersonaRoutes(app)` 之后调用 `registerSensitiveDocRoutes(app)`（沿用既有 Fastify 鉴权钩子） |
| 服务端验收 | `server/scripts/check-sensitive-docs.mts` | 临时 DB + 随机端口 + 真实 HTTP 请求，共 106 条断言 |
| App 服务 | `app/lib/services/sensitive_docs_service.dart` | 与其它 service 一致的 `X-API-Key` + baseUrl 风格；模型、校验、`SensitiveDocsService`、可替换的 `SensitiveDocsApi` |
| App 页面 | `app/lib/pages/sensitive_docs_page.dart` | 列表、到期 chip、表单、二次确认、reveal 倒计时自动隐藏、审计面板、删除确认 |
| App 入口 | `app/lib/pages/profile_page.dart` | 在 `profile_payment_inbox_entry` 之后新增 `profile_sensitive_docs_entry`（标题「证件与保单保险箱」） |
| App 测试 | `app/test/sensitive_docs_test.dart` | fake service 的 9 个 widget 测试 |
| 文档 | `docs/v16/sensitive-docs.md` | 本文 |

未改动 `schema.sql`、`db/index.ts`、`pubspec.yaml`（**没有新增依赖**，也没有引入 `local_auth`）。表由 `ensureSensitiveDocsSchema()` 在首次调用时用独立 `CREATE TABLE IF NOT EXISTS` + 补列迁移创建。

## 2. 数据模型

### 2.1 `sensitive_docs`（一行一条证件/保单）

| 列 | 说明 |
|---|---|
| `id`, `owner_id`, `created_at`, `updated_at`, `deleted_at` | 归属与时间；删除是软删（保留行用于审计追溯） |
| `title`, `doc_type`, `holder`, `issuer`, `issued_at`, `expiry_date`, `remind_days`, `attachments_json` | 非敏感元数据。`doc_type ∈ {id_card, passport, insurance_policy, other}`；`remind_days ∈ {30, 60, 90}` 默认 30 |
| `doc_no_enc`, `policy_no_enc`, `note_enc` | **仅密文信封**（或 NULL）。`note` 即安全备注 |
| `doc_no_masked`, `policy_no_masked`, `has_doc_no`, `has_policy_no`, `has_note` | 服务端生成的脱敏串与存在标记，供列表/详情直接返回，不解密 |

`attachments_json` 只允许元数据数组（最多 10 项）：`{name ≤200, mime ≤100, size ≤100MB, local_ref ≤500}`；`local_ref` 仅接受本机引用（如 `file:///...`、本地相对路径或本机 `content://` 范围内），`http/https/ftp/data/ws/wss` 及协议相对 URL 一律拒绝，不存第三方 URL。

### 2.2 `sensitive_doc_access_audits`

`id, doc_id, owner_id, actor_id, actor_name, action, purpose, at`。每次成功 `reveal` 写一条 `action='reveal'`，`purpose` 为空时默认「查看证件明文」。**表中没有任何明文字段**；软删后记录仍可查审计（`GET /:id/audit` 按行 `owner_id` 判权）。

### 2.3 输入限额（服务端强制，400 JSON）

`title ≤100`、`doc_no ≤80`（创建必填）、`policy_no ≤80`、`holder ≤100`、`issuer ≤120`、`note ≤5000`、`purpose ≤120`、附件 ≤10 个、附件名 ≤200、mime ≤100、local_ref ≤500、size ≤100MB。日期为 `YYYY-MM-DD` 且须为真实日期；`expiry_date` 不能早于 `issued_at`。所有 SQL 均为 `better-sqlite3` 预编译参数绑定，不拼接用户输入。

## 3. 加密设计（`vault-crypto.ts`）

- 算法：**AES-256-GCM**，每条记录每个字段每次加密都用 `crypto.randomBytes(12)` 生成**新 IV**，auth tag 16 字节。
- 密文信封：`lsv1.<keyId>.<iv b64url>.<tag b64url>.<ciphertext b64url>`（5 段，`lsv1` 为版本）。
- **AAD = `lsv1|<recordId>|<field>`**（field 为 `doc_no` / `policy_no` / `note`）。把密文从一个字段挪到另一个字段、或把整行密文复制到另一条 `id` 的记录上，解密都会认证失败（`VaultDecryptError` → API 返回 500 `vault_decrypt_failed`，绝不返回半截明文）。
- 密钥来源（仅环境变量，不落库、不进前端、不打日志）：
  - `LIFEOS_VAULT_KEY`（必填才可用）：64 位 hex（32 字节）或 base64 解码后恰为 32 字节 → 直接作密钥；否则视为口令（≥8 字符），用 **scrypt（N=16384, r=8, p=1，salt = `lifeos-vault-key:<keyId>`，固定以便重启后一致）** 派生 32 字节。可用 `scrypt:` 前缀显式强制口令模式。
  - `LIFEOS_VAULT_KEY_ID`：当前 key id，默认 `v1`，只允许字母/数字/`_`/`-`，最长 32。
  - `LIFEOS_VAULT_PREVIOUS_KEYS`（可选）：JSON 对象 `{"旧keyId":"旧密钥字符串"}`，**只用于解密**旧密文；新写入永远使用当前密钥。
- 没有 `LIFEOS_VAULT_KEY` 时：`vaultStatus()` 报 `available=false`；创建/更新写敏感字段/揭示明文全部抛 `VaultUnavailableError` → **HTTP 503** `{error:'vault_unavailable', message:...}`；`GET /api/sensitive-docs/status` 返回 `vault.available=false`，App 显示不可用横幅。**不存在明文回退路径**（创建时 `doc_no` 必填且必须加密成功才入库）。
- 密钥配置错误（例如 `LIFEOS_VAULT_KEY` 解出来不是 32 字节、previous keys JSON 非法）按不可用/配置错误处理，不会降级成明文。
- 明文只出现在：加密函数的入参、reveal 成功的响应体、Flutter 端 `SensitiveDocReveal` 内存对象与 SelectableText。服务端不打印请求体/明文；加解密错误只抛固定文案异常。

### 3.1 生成与保管

```bash
# 推荐：32 字节随机密钥（base64），只写进部署环境的 secret / .env（本仓库未碰 .env）
openssl rand -base64 32        # 或 openssl rand -hex 32
# 设置（示例，值请自行生成，不要提交到 git）：
# LIFEOS_VAULT_KEY=<32字节随机密钥>
# LIFEOS_VAULT_KEY_ID=v1
```

- 推荐只把高强度随机值放 `LIFEOS_VAULT_KEY`；口令派生（scrypt）是给「只能记住口令」的场景兜底，熵低的口令可被离线爆破（拿到 DB 的人可对每条密文做口令猜测）。
- **备份密钥与备份数据库同等重要**：只备份 DB 不备份密钥 = 永久无法解密；密钥泄漏 + DB 泄漏 = 全部字段裸奔。轮换前先确认旧密钥在 `PREVIOUS_KEYS` 中且所有旧密文可读。

### 3.2 轮换流程与风险（本增量只做到「读旧解新」）

1. 生成新密钥 `K2`，设 `LIFEOS_VAULT_KEY=K2`、`LIFEOS_VAULT_KEY_ID=v2`，把旧密钥放进 `LIFEOS_VAULT_PREVIOUS_KEYS='{"v1":"<K1>"}'` → 旧记录解密走 `v1`，新写入/更新走 `v2`。
2. **注意：本增量没有批量重加密脚本/接口**。旧记录不会自动换成 `v2`，需要在 App 里对每条记录「编辑并重新保存敏感字段」（密文与 AAD 随之用新键重写）。清理 `PREVIOUS_KEYS` 里 `v1` 之前，务必确认所有旧记录已被重写，否则这些记录 reveal 会失败（返回 500，不会泄露明文）。
3. 删除旧密钥后旧密文永久不可解；轮换期间 `PREVIOUS_KEYS` 与当前密钥同处进程环境，任一泄漏都等于旧数据泄漏。

## 4. API 契约（沿用既有 Fastify 鉴权：`Authorization: Bearer <api_key>` 或 `X-API-Key`）

所有响应都是 JSON。角色沿用现有 `members`（`role=admin` 为管理员，其余为普通成员）。通用错误格式 `{ "error": "<code>", "message": "<中文可读说明>" }`：`400 bad_request` 输入不合法、`401` 未认证、`403 forbidden` 越权、`404 not_found` 不存在/已删除/对普通成员不可见、`503 vault_unavailable` 未配置密钥或密钥配置错误、`500 vault_decrypt_failed` 密文被篡改或 key id 不可解。

| 方法与路径 | 说明 |
|---|---|
| `GET /api/sensitive-docs/status` | `{ vault: { available, key_id, ... }, schema_ready }`，不含任何密钥材料 |
| `GET /api/sensitive-docs?owner_id=&doc_type=&expiry_status=&q=&limit=` | 脱敏列表。普通成员只能看自己（默认 `owner_id=自己`，显式请求他人 403）；管理员默认 `all`，可用 `owner_id=<成员id>` 过滤。`doc_type` 可选过滤类型，`expiry_status ∈ {expired, expiring, ok, none}`，`q` 对标题/持有人/签发机构做模糊过滤（不搜密文字段），`limit` 默认上限内截断。返回 `{ items, count, owner_id, masked_only: true, vault }` |
| `GET /api/sensitive-docs/expiring?days=30&owner_id=` | 到期/已过期提醒：普通成员仅本人，管理员默认全部或按 `owner_id` 过滤；`days` 为 1..365 整数（默认 30），返回到期日已过或未来 `days` 天内的记录（同样只含脱敏视图）。非数字/越界 400 |
| `GET /api/sensitive-docs/:id` | 脱敏详情 `{ doc }`。普通成员仅本人，他人 404；管理员可读任意 |
| `POST /api/sensitive-docs` | 创建，body：`title*`, `doc_type`, `doc_no*`（敏感）, `policy_no`（敏感）, `holder`, `issuer`, `issued_at`, `expiry_date`, `note`（敏感）, `attachments`, `remind_days`。只能为本人创建（非本人 `owner_id` → 403）。返回 `201 { doc }`（脱敏视图），`Cache-Control: no-store` |
| `PUT /api/sensitive-docs/:id` | 仅记录所有者本人更新（非本人 404；管理员也不能代改，路由只传 `actor.id`）。**字段为 part-update 语义**：未出现的字段保持原值；`doc_no`/`policy_no`/`note` 一旦提供就重新加密（`doc_no` 提供时不能为空串；`policy_no`/`note` 传空串表示清除）；不允许通过更新改 `owner_id`/`member`（400）。返回 `{ doc }` 脱敏视图，响应 `no-store` |
| `DELETE /api/sensitive-docs/:id` | 仅所有者本人。软删并在同一事务里把 `doc_no_enc/policy_no_enc/note_enc` 置 NULL、清空脱敏串与存在标记；返回 `{ deleted: true, id }`。之后列表/详情/reveal 均 404，审计仍可查 |
| `POST /api/sensitive-docs/:id/reveal` | 显式查看明文。body 可选 `{ "purpose": "..." }`。本人或管理员可调用（普通成员越权 403；管理员跨成员查看时审计 `actor` 记为管理员本人）。**先解密成功再写审计**（同一事务），返回 `{ reveal: { id, doc_no, policy_no, note, revealed_at, auto_hide_seconds: 30, audit_id } }`，`Cache-Control: no-store, no-cache, must-revalidate, private`、`Pragma: no-cache`、`X-Content-Type-Options: nosniff`。未配置密钥 503，篡改/换绑 500 |
| `GET /api/sensitive-docs/:id/audit?limit=` | 仅本人或管理员（其他成员 403）。返回 `{ items: [{ id, doc_id, actor_id, actor_name, action, purpose, at }], count, doc_id }`，按时间倒序；软删后仍可查 |

补充：
- 列表/详情/expiring 的每个 item 只包含 `id, owner_id, title, doc_type, doc_no_masked, has_doc_no, policy_no_masked, has_policy_no, has_note, holder, issuer, issued_at, expiry_date, attachments, remind_days, expiry_status, days_to_expiry, created_at, updated_at`，**没有 `doc_no` / `policy_no` / `note` / `*_enc` 字段**。
- `expiry_status` 由服务端按当天日期计算：`none`（无到期日）、`expired`（已过）、`expiring`（距到期 ≤ `remind_days`）、`ok`（其余）；`days_to_expiry` 为整数天数（已过为负）。
- 脱敏规则：保留前后少量字符、中间以 `*` 填充（长度 ≤8 的号码更保守），见 `maskNumber`。脱敏串只是展示辅助，仍属于个人数据，接口同样受 owner 隔离保护。
- 路由注册在既有认证作用域内，未新增免鉴权端点；审计与 reveal 的跨成员行为已由验收脚本覆盖。

## 5. Flutter 端

### 5.1 服务层

`app/lib/services/sensitive_docs_service.dart` 与现有 service 一致：`SensitiveDocsService({required baseUrl, required apiKey, http.Client? client, Duration timeout})`，请求头 `X-API-Key: <apiKey>`，解析 `{doc}` / `{reveal}` / `{items}`。异常统一为 `SensitiveDocsApiException(statusCode, message, code)`（`isVaultUnavailable` 即 503）；错误文案不包含密钥或明文。抽象接口 `SensitiveDocsApi` 让测试可注入 fake。`SensitiveDocDraft.toJson({required bool isCreate})`：创建时发送全部字段；编辑时**留空的敏感字段不发送**以保持原值（因此 App 里不能用留空来清除已保存的保单号/备注）。`validateSensitiveDocDraft` 与服务端限额/日期规则一致（标题必填、创建时证件号必填、日期格式与先后、提醒天数 30/60/90）。

### 5.2 页面（`sensitive_docs_page.dart`）

- 入口：`ProfilePage` 的卡片中、`profile_payment_inbox_entry` 之后新增 `profile_sensitive_docs_entry`（「证件与保单保险箱」）；未配置 API Key 时 SnackBar 提示先连接服务器。
- 列表：顶部如实说明「系统生物识别尚未接入」；当 `status.available=false` 时显示内联不可用横幅；统计 chip（共 N 条仅脱敏、已过期、即将到期）；类型筛选 ChoiceChip；每张卡片显示类型图标、标题、类型名、持有人/签发、**到期状态 chip**（已过期/即将到期/有效/未设置 + 天数）、脱敏证件号、脱敏保单号、「含安全备注（已加密）」、到期日、附件数量。**列表阶段绝不调用 reveal，也绝不持有完整明文。**
- 加载态（首次 loading 指示 + 文案；刷新为顶部线性进度 + 下拉刷新）、空态（区分「还没有证件或保单」与类型筛选下为空，带新增按钮）、错误态（加载失败原因 + 重试；已有数据时显示内联错误条）。全部 `ListView` 可滚动、`Wrap`/`Expanded` 防窄屏溢出；未使用任何 `AlertDialog`——表单、二次确认、删除确认、审计全是 bottom sheet / 内联卡片，SnackBar 只做保存/删除结果提示。
- 新增/编辑表单：标题、类型下拉、证件号（obscure 输入，创建必填/编辑留空不改）、可选保单号、持有人、签发机构、签发日期、到期日期（`YYYY-MM-DD` 提示）、到期提前提醒（30/60/90 天 ChoiceChip）、安全备注（多行，加密保存）。客户端校验失败在表单内 `form-error` 内联列出；服务端错误（含 503）也内联显示、不关闭表单、不落明文。
- 查看明文：点击「查看明文」→ 页面内二次确认面板 `_RevealConfirmSheet`（说明未接系统生物识别、本次显示 30 秒并写审计）→ 用户点 **「我确认在私密环境查看」**（`kSensitiveDocRevealConfirmText`）才调用 `revealDoc(id, purpose: '本人在私密环境查看：<标题>')`；取消不调用 API。成功后在同一卡片的醒目区块显示证件号/保单号/安全备注（`SelectableText`，无复制按钮），`reveal-countdown` 每秒递减；支持「立即隐藏」。**满 30 秒（或 `auto_hide_seconds`）自动取消定时器、清空 `_revealed/_revealedId` 并显示内联提示「明文已自动隐藏」**；离开页面 `dispose` 同样取消定时器并清除引用；同一时刻最多只保留一条记录的明文。reveal 失败显示内联错误，不残留任何明文。编辑同一记录或删除时会先作废旧明文。
- 审计入口：每张卡片「审计记录」→ `_AuditSheet`（`FutureBuilder`，加载/失败重试/空态「暂无查看记录…」/列表），每条显示动作 chip（`查看明文`）、操作者姓名、用途、UTC 时间；面板同样不含任何明文。软删后审计保留，但 App 列表不再展示该记录（删除前可查看）。
- 删除：卡片「删除」→ 确认面板 → `DELETE` → 刷新列表 + SnackBar 说明密文已抹除；审计仍在服务端保留。

### 5.3 生物识别现状（如实声明，不夸大）

- `pubspec.yaml` **没有 `local_auth` 或其他生物识别插件**；本次按要求不新增依赖，因此**系统指纹/人脸/设备凭证未接入**。
- 现有降级：查看明文前必须经过页面内二次确认（「我确认在私密环境查看」），并在页面顶部与确认面板明确告知「系统生物识别尚未接入、当前为页面内二次确认、安全强度低于指纹/人脸校验」。
- 这意味着：拿到已解锁设备的人若同时能操作 App，就能在确认后查看明文；二次确认是防误触/提醒，不是强认证。后续接入 `local_auth` 时应把它放在调用 `revealDoc` 之前（`authenticate(localizedReason: ..., options: biometricOnly:false)` 允许设备凭证回退），认证失败/取消即不请求服务端，且服务端审计仍应保留。

## 6. 威胁模型与边界（务必读）

**能防的**：只读数据库文件/备份的人拿不到证件号、保单号、备注明文（无密钥时只是 AES-GCM 密文 + 少量脱敏串）；同一服务内其他普通成员无法读取或解密他人记录（owner 隔离 + 403/404 + 审计）；密文被篡改、字段互换、整段搬到另一条记录会被 GCM 认证拒绝；列表/详情/日志/错误响应不泄露完整明文；密钥未配置时不会明文落库；查看动作有谁/何时/哪条/用途的审计。

**不能防 / 仍需信任的**：
1. **这不是端到端零知识加密**。密钥在服务端进程环境里，解密也在服务端完成；服务端进程被控、运维/管理员读取环境变量、或拥有服务器权限的人仍可解密所有字段。管理员角色按设计可以 reveal 任一记录（会入审计，`actor` 为管理员本人）。
2. **传输安全依赖 HTTPS**。服务端与 App 之间明文只在 TLS 通道里出现；现有 App 默认允许 `http://` 局域网地址，若走明文 HTTP，同网段可窃听 reveal 响应与 API Key。生产必须在反代/隧道层启用 HTTPS，并考虑证书校验；本增量未强制 TLS。
3. **App 端明文存在于进程内存 30 秒**，系统截图、录屏、悬浮窗、无障碍/调试工具、被攻破的设备不在防护范围；页面未加 `FLAG_SECURE`（Android）/防截屏处理。剪贴板未提供复制入口，但 `SelectableText` 长按系统复制仍可能把明文放进剪贴板（系统行为，未拦截）。
4. **加密不保护元数据**：标题、类型、持有人、签发机构、日期、脱敏前 4 后 4 位、是否存在备注、附件名/大小/本机路径仍是明文列，DB/备份读者可见；脱敏串仍有部分 PII。`q` 搜索也只搜这些明文元数据。
5. **审计不是防篡改日志**：审计表与业务表同库，拥有 DB 写权限的人可改/删审计记录；仅记成功 reveal（失败尝试不记）；未做独立的只追加存储或哈希链。审计记录保留 `actor_id/actor_name` 快照与 `purpose`（用户可填 ≤120 字，客户端固定前缀 + 标题），不记明文。
6. **密钥轮换手工**：没有自动重加密任务（见 §3.2）；`PREVIOUS_KEYS` 期间旧密钥仍在环境里。
7. **客户端二次确认不是生物认证**；未接入 `local_auth`、未做 root/越狱检测、未做 App 锁屏/超时重锁、未做防肩窥遮挡（30 秒后自动隐藏是唯一自动措施）。
8. **附件只存元数据**，不上传/不加密文件本体；本机引用指向的文件安全性由设备负责，第三方 URL 被拒绝。
9. 审计接口与 reveal 接口只靠现有 API Key 鉴权；API Key 泄漏等同账号失守（既有整体风险，本增量未改认证体系）。

## 7. 验收与实际测试结果（2026-12-20，真实执行）

| 命令（工作目录） | 实际结果 |
|---|---|
| `cd server && npx tsx scripts/check-sensitive-docs.mts` | **RESULT: 106 passed, 0 failed**（临时 DB：`mkdtemp` 后设置 `process.env.DB_PATH`，随机端口 `127.0.0.1:0`，真实 `fetch`；不触碰真实数据库/`.env`） |
| `npx tsc --noEmit -p server/tsconfig.json`（在 `D:\AI AL\lifeos`） | 最终 **exit 0，无输出**。过程中曾因其他代理正在修改的 `server/src/lib/anniversaries.ts`（`calendar_type` 可选性，非本任务文件）报错；本任务两个 lib 文件早前的 `noUncheckedIndexedAccess` 错误已修复，该文件现也已被其负责人修好 |
| `cd app && flutter test --no-pub test/sensitive_docs_test.dart` | **+9: All tests passed!**（约 3 秒；fake service，无真实 API） |
| `cd app && flutter analyze --no-pub lib/services/sensitive_docs_service.dart lib/pages/sensitive_docs_page.dart lib/pages/profile_page.dart test/sensitive_docs_test.dart` | 共 9 条 **全部为 info**，**0 error / 0 warning**：其中本任务新文件只有 2 条 `deprecated_member_use`（`package:flutter/material.dart`，与仓库既有页面一致的 SDK 级弃用 info，全部旧文件同样存在）与 0 条其他 info；另 7 条是 `profile_page.dart` 既有 info（同一 material 弃用 + 6 条既有 `use_build_context_synchronously`）。因仓库存在 info，`flutter analyze` 退出码为 1 |

### 7.1 服务端脚本覆盖（`check-sensitive-docs.mts`，106 断言）

- `vault-crypto` 单元级：AES-256-GCM 往返、随机 IV 两次密文不同、信封 5 段含 `lsv1`/keyId、错误密钥失败、篡改密文/篡改 tag/篡改 IV 失败、AAD 换绑（换 `recordId`、换 `field`）失败、错误口令/非法密钥配置、key 轮换（新密钥加密、旧密钥放 `LIFEOS_VAULT_PREVIOUS_KEYS` 可解旧密文）、`isVaultEnvelope`/`safeEqual` 等。
- HTTP/API（Fastify 真实监听 + fetch）：临时库 bootstrap 管理员 + 普通成员 A/B；无密钥时 `status` 不可用、创建/reveal 均 503 且 **DB 中不出现明文**；配置密钥后 status 可用；创建返回 201 与脱敏视图且响应体不含明文；列表/详情/expiring 不含明文且 `masked_only:true`；脱敏格式；PUT 更新重新加密、未提供字段保持原值、空串清除可选敏感字段、跨成员更新 404/不可改 owner；DELETE 软删后列表/详情/reveal 404 且 DB 中密文列与脱敏串被抹掉、审计仍可查；reveal 返回正确明文且 `audit_id`/`auto_hide_seconds=30`、写审计（actor、purpose、时间、doc_id）且审计响应不含明文；A 看不到/改不到 B 的记录、`owner_id=B` 过滤 403、管理员可按 owner 过滤与 reveal（审计 actor 为管理员）；`expiring?days=` 过滤（含默认 30、自定义天数、非法 days 400）与 owner 过滤；不存在的 id/非法 id 404 JSON；`/api/resource/sensitive_docs` 不暴露为通用资源；密钥轮换后旧记录仍可 reveal；篡改 DB 中密文后 reveal 返回 500 `vault_decrypt_failed` 且不写审计/不泄露明文；带 `purpose` 的自定义用途入审计并正确返回。

### 7.2 Flutter 测试覆盖（9 个，全部通过）

1. 列表只显示脱敏号码与到期状态 chip（含「含安全备注（已加密）」），不触发 reveal、无 AlertDialog、无完整明文。
2. 空态 + 无密钥可用性横幅（`vault-unavailable-banner`）。
3. 错误态显示原因 → 点重试恢复列表。
4. 新增表单校验：标题/证件号必填、日期格式、到期早于签发均拦截且不调用 API；填写合法数据（含敏感备注、提醒 90 天）提交后 fake 收到原值草稿，列表只出现脱敏号码、不出现任何明文。
5. 创建时服务端 503：表单内联错误、不关闭、不出现新记录、无 AlertDialog。
6. 查看明文全流程：取消确认不调用 reveal；确认后 reveal 调用一次且 purpose 含「本人在私密环境查看」与标题；明文显示；`pump(10s)` → 剩 20 秒仍显示；`pump(19s)` → 剩 1 秒仍显示；`pump(1s)` → 自动隐藏、提示出现、全树无明文；再 `pump(10s)` 不重现；审计面板列出动作/操作者/用途且无任何明文。
7. 「立即隐藏」清除明文、取消倒计时（再推进 40 秒保持隐藏且无定时器异常）。
8. reveal 失败（503）内联报错且无明文；重试成功后正常显示并跑完 30 秒自动隐藏，无遗留定时器。
9. 窄屏 320×568：列表、确认面板、明文面板、表单可滚动且 `tester.takeException()` 均为空（无 overflow）。

## 8. 真机待验清单（本次未做）

- [ ] 真机 + 真实 HTTPS/反代环境下走通新增 → 列表脱敏 → 二次确认 → reveal → 30 秒隐藏 → 审计面板；确认 `Authorization`/`X-API-Key` 与现有登录态一致。
- [ ] 横屏/分屏/小屏（≤320dp 宽、大字体/系统字号放大 1.3–2.0）下列表、表单键盘弹出、bottom sheet 滚动与保存按钮可达性。
- [ ] 后台切换/锁屏/来电/被杀进程后返回：确认明文不残留在最近任务缩略图（当前未加防截屏，需真机确认实际表现），离开页面后内存对象释放。
- [ ] 真机输入法对证件号/备注（含中文、表情、超长文本）的输入、粘贴、撤销表现；`SelectableText` 长按复制对剪贴板的影响评估。
- [ ] 定时器在系统时间变化、App 进入后台（Flutter 定时器可能暂停）时的实际隐藏时延；必要时改为在恢复前台时按 `revealedAt` 校验。
- [ ] 真实密钥配置（hex/base64/口令三种）、轮换步骤（`PREVIOUS_KEYS`）与备份/恢复演练；确认服务日志中无明文、无密钥。
- [ ] 接入 `local_auth` 后的生物识别成功/失败/回退设备 PIN/取消/锁定 5 次等场景（当前版本不含该依赖，未验）。
- [ ] 管理员跨成员 reveal 与普通成员越权的真机/MiniApp 表现（UI 未区分管理员视图；管理员也只在列表里看到自己的记录，跨成员操作目前仅 API 可用）。
- [ ] 软删后审计在 App 内无法再从列表进入（当前设计）；如需「已删除记录的审计归档入口」为后续事项。

## 9. 明确未做 / 后续

- 系统生物识别（`local_auth`）与设备凭证、App 级锁屏、防截屏/防录屏。
- 客户端本地生成密钥的真正端到端零知识加密（本增量是服务端持钥字段级加密）。
- 密钥轮换的批量自动重加密任务；HSM/KMS 托管与密钥审计；多密钥版本的自动迁移。
- 审计的防篡改（只追加存储/哈希链/异地转发）、失败查看尝试的审计、管理员专用跨成员查看 UI。
- 服务端强制 HTTPS、附件文件本体的加密上传与下载、全量静态加密（SQLCipher 等）。
- `doc_no`/`policy_no` 的格式校验（当前仅长度与必填校验，证件类型决定格式的规则未做）。
