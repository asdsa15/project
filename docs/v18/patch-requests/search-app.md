# patch-request — search-app（app.ts 接线 `GET /api/search`）

**对象**：`server/src/app.ts`（本代理禁止修改，仅提出 patch 请求）。
**新文件**：`server/src/routes/search.ts`（已就绪，导出 `registerSearchRoutes(app: FastifyInstance): void`）。
**未修改**：`server/src/db/fts.ts`、`server/src/db/index.ts`、`server/src/db/schema.sql`、`app/lib/main.dart`（FTS 现有能力已够用，无需 patch）。

## 需要 lead 合入的两行

以下行号以 2026-12-20 23:31 本地 `server/src/app.ts`（共 599 行）为基准，精确到行：

### 1) import（第 41 行 `import { HttpError } from './lib/sync.js';` 之后、第 42 行 `import { z } from 'zod';` 之前）

```diff
@@ -39,6 +39,7 @@
 import { registerSummarizeRoutes } from './routes/summarize.js';
 import { runAutomationRules } from './lib/rules.js';
 import { HttpError } from './lib/sync.js';
+import { registerSearchRoutes } from './routes/search.js';
 import { z } from 'zod';
 import { randomUUID } from 'node:crypto';
```

### 2) 注册（第 594 行 `registerV20Routes(app);` 之后、第 596 行 `return app;` 之前）

```diff
@@ -591,6 +592,7 @@
   await registerEventRoutes(app);
   await registerFamilyChatRoutes(app);
   await registerSummarizeRoutes(app);
   registerV20Routes(app);
+  registerSearchRoutes(app);
 
   return app;
 }
```

> 位置说明：必须放在全局 `onRequest` 鉴权钩子（`authenticate`）注册之后的这段路由注册区（本文件 562–594 行），与其它 `registerXxxRoutes(app)` 并列；`registerSearchRoutes` 为同步函数，无需 `await`。若其他代理合入后行号偏移，请以 `registerV20Routes(app);` 这一行定位插入点（紧邻其后）。

## 合入后验证

```powershell
cd "D:\AI AL\lifeos\server"
npx tsc --noEmit
npx tsx scripts/check-v18-search.mts
```

- 合入前：脚本打印 `NOTE  app.ts 尚未注册 /api/search，脚本内已临时 registerSearchRoutes(app)`，73 项通过（临时自注册兜底）。
- 合入后：脚本应打印 `NOTE  app.ts 已注册 /api/search，走真实接线`，同样应 73 项通过、0 失败。

## 接线正确性说明

- 路由路径 `GET /api/search`，仅声明 `app.get`，与既有 `/api/*` 路由一样受全局 `onRequest` 鉴权保护（无 X-API-Key → 401）。
- 错误包络复用 `HttpError` → app.ts 全局错误处理器输出扁平 `{ error: 'invalid_query', message }`（400）。
- 不需要改动 `db/index.ts` 或 `schema.sql`：FTS 索引表/触发器/队列由 `fts.ts` 自管理（`migrateFtsIndex` 在 `searchFts` 内懒执行）；`asset_documents` 表已在现有 `schema.sql` 中。
- 不新增环境变量、不新增 npm 依赖。
