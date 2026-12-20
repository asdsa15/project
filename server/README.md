# LifeOS 后端

## 1.4.1 更新

- 已部署设备按[离线升级说明](../release/1.4.1/部署与验收.md)操作。下方旧构建说明适用于开发环境。独立 Docker 构建使用 server/package-lock.json 和 npm ci。
- 列表接受 limit（最多 2000）与 offset。以 next_offset 为空作为结束条件，保留原有 since。相同请求可携带 If-None-Match，收到 304 时复用当前用户该页缓存。分页使用业务排序加主键，跨页没有数据库快照。
- POST /api/actions/commit 支持 ai、renew、buy。AI 以成员、会话、消息定位提案，续费按订阅和当期扣费日去重，购入按成员和心愿记录去重。服务端在同一 SQLite 事务内写入变更和操作回执。
- AI_WINDOW_HOURS 默认 5，AI_WINDOW_TOKEN_LIMIT 默认 5000000。对话、周报、月度洞察、简报、交易与课表识图共用成员窗口。单进程同一成员只运行一个模型请求。用量缺失时估算，窗口限制在调用前检查，单次调用仍可能跨过上限。快递查询独立限频，不按模型 token 计算。
- 运行 `npm run build` 后执行 `node scripts/regression.mjs`。测试使用临时数据库和模拟模型响应。不要把测试脚本、数据库、.env 或密钥加入发布包。

Fastify + TypeScript + SQLite 的轻量家庭后端，面向 2 核 2G 私有云，家庭 ≤6 人共用。

## 目录结构

```
server/
├─ src/
│  ├─ index.ts              启动入口（listen + 优雅关闭 + 定时备份）
│  ├─ app.ts                组装 Fastify 实例、鉴权钩子、成员管理
│  ├─ config.ts             zod 校验环境变量
│  ├─ auth/index.ts         API Key 哈希/校验、成员查询、首次引导
│  ├─ db/
│  │  ├─ schema.sql         13 张表定义（含 CHECK 约束与索引）
│  │  ├─ index.ts           连接、PRAGMA、nowIso
│  │  ├─ backup.ts          VACUUM INTO 一致性快照 + 滚动保留
│  │  └─ seed.ts            手工建成员（打印明文 Key）
│  ├─ lib/
│  │  ├─ resources.ts       资源注册表：可见性、可写字段、必填、枚举
│  │  └─ sync.ts            列表/读取/upsert/软删，服务端强制可见性过滤
│  ├─ routes/resources.ts   泛型 CRUD + 批量 sync 路由
│  └─ jobs/backup-schedule.ts 每日 03:00 自动备份
├─ scripts/
│  ├─ verify.ts             33 项集成验证（app.inject，无需起服务）
│  ├─ verify-http.mjs       14 项 HTTP 端到端验证（需服务已启动）
│  ├─ copy-assets.mjs       构建后把 schema.sql 同步进 dist
│  └─ backup-once.ts        手动备份一次
└─ .env.example             环境变量模板
```

## 快速开始（本机开发）

```bash
cd server
npm install
cp .env.example .env        # 按需修改 LIFEOS_ADMIN_KEY
npm run dev                 # tsx watch，改代码自动重启
```

生产构建：

```bash
npm run build               # tsc + 复制 schema.sql
npm start                   # node dist/index.js
```

## 验证

```bash
npm run verify              # 33 项，覆盖可见性隔离、越权、幂等、软删、备份
npm run verify:http         # 14 项，需先 npm start
```

> 注意：`verify` 走 `tsx` 加载器，在 Node 24 上曾触发 better-sqlite3 的原生析构竞态。
> 已通过升级 better-sqlite3 至 13.x 解决；若再遇到，改用 `node dist/...` 方式运行。

## API 速查

所有 `/api/*` 请求需带请求头 `X-API-Key: <成员的 Key>`。

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/healthz` | 免鉴权健康检查 |
| GET | `/api` | 资源目录（含 `required` 与 `enums` 约束） |
| GET | `/api/me` | 当前成员身份 |
| GET | `/api/{resource}` | 列表，支持 `?since=&limit=&includeDeleted=` |
| GET | `/api/{resource}/{id}` | 单条，越权一律 404 |
| PUT | `/api/{resource}` | 幂等 upsert，请求体为扁平对象（含 `id`） |
| POST | `/api/{resource}/sync` | 批量 upsert，`{ rows: [...] }`，最多 500 条 |
| DELETE | `/api/{resource}/{id}` | 软删除 |
| GET | `/api/members` | 成员列表（仅 admin） |
| POST | `/api/members` | 新增成员，明文 Key 仅返回一次（仅 admin） |
| DELETE | `/api/members/{id}` | 吊销成员（仅 admin） |

### 请求体格式

**扁平结构**，`id` 与其他业务字段同级，不要包一层 `data`：

```json
{
  "id": "客户端生成的 UUID",
  "title": "周末买牛奶",
  "is_completed": false
}
```

复合主键资源（`metrics`）的 `id` 用 `|` 连接：`"<owner_id>|<metric_date>"`。

### 资源可见性

| 可见性 | 资源 | 行为 |
| --- | --- | --- |
| `shared` | transactions / subscriptions / assets / trips / certificates | 全员可读写，`owner_id` 仅作记录人留痕 |
| `private` | goals / metrics / inbox | 按 `owner_id` 隔离，服务端强制覆写为本人 |
| `hybrid` | todos | 本人私有 + `owner_id IS NULL` 的全家共享事件行 |
| `server` | briefings / reports | 只读，客户端写入返回 404/405 |

`hybrid` 的归属规则：未声明 `owner_id` 时，`source_type` 以 `auto_` 开头 → 全家共享，否则 → 本人私有。
普通成员不能显式创建无主待办（防绕过隔离），admin 可以。

### 同步协议

- 客户端生成 UUID，`PUT` 幂等写入
- 冲突按 `updated_at` 较新者胜
- 软删除用 `deleted_at`，列表默认过滤，`?includeDeleted=1` 可取回
- 增量同步：`?since=<cursor>`，响应头 `x-lifeos-cursor` 为下轮游标（`updated_at` 升序保证单调）

### 错误约定

| 状态码 | `error` | 含义 |
| --- | --- | --- |
| 400 | `invalid` | 字段缺失或枚举越界，消息点名合法取值 |
| 401 | `unauthorized` | Key 缺失/错误/已吊销 |
| 403 | `forbidden` | 越权写 |
| 404 | `not_found` | 记录不存在或无权访问（不泄露存在性） |
| 405 | `readonly` | 资源为服务器生成 |
| 409 | `conflict` | **仅**唯一约束冲突（如重复 `source_key`） |
| 429 | `rate_limited` | 超出单 Key 每分钟配额 |

## 运维

- 每日 03:00 自动备份到 `BACKUP_DIR`，保留 `BACKUP_KEEP` 份
- 手动备份：`npm run db:backup`
- 备份用 `VACUUM INTO` 生成一致性快照；**不要**直接拷贝 `.db` 主文件，WAL 模式下会得到不一致副本
- 成员吊销后需同时从组网设备移除该成员
