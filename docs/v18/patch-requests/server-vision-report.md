# patch-request — server-vision-report

**结论：无阻塞性 patch 请求。** `app.ts` 注册 `registerSummarizeRoutes(app)` 与 `index.ts` 简报 cron 均已完成；未修改 `schema.sql`、`db/index.ts`、`lib/ai-data.ts`、`routes/ai.ts`。

## 可选（非阻塞）：`briefing_personal_digests` 合入 schema

v1.8 融合简报的个人摘要区块当前保存在自管理表（由 `server/src/lib/briefing.ts` 首次读写时 `CREATE TABLE IF NOT EXISTS` 创建），以避免并行阶段修改 `schema.sql`/`db/index.ts`：

```sql
CREATE TABLE IF NOT EXISTS briefing_personal_digests (
  owner_id     TEXT NOT NULL,
  brief_date   TEXT NOT NULL,              -- YYYY-MM-DD（东八区）
  digest_json  TEXT NOT NULL,
  generated_at TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  PRIMARY KEY (owner_id, brief_date)
);
```

`daily_briefings` 现有列未改动，读取简报时按 `(owner_id, brief_date)` 关联挂载为 `briefing.personal_digest`（历史/共享报表无记录时为 `null`）。建议 lead 在统一收口 schema 时把该 DDL 纳入 `schema.sql` 与迁移；即使不合入，运行时也会自动建表，不影响功能。

## 其他说明

- 未修改 `server/src/lib/llm.ts`；`git diff` 中该文件的改动来自其他并行工作，不属于本代理。
- `facts.budgets` 保持既有字段结构（不附加 `drilldown`），以确保既有 `check-reports.mts` 的 `deepEqual` 断言通过；预算下钻入口由 `facts.anomalies.drilldowns` 与 `facts.key_numbers[*].drilldown` 提供。若前端需要 `facts.budgets.items[*].drilldown`，需同步调整旧检查脚本后另行补充。
