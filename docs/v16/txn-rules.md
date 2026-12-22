# v1.6 记账轻量规则（事务规则）

## 目标

用**一条文本「包含」条件**记住常见商户/备注对应的分类，减少每次手动选分类。不做布尔表达式、正则、脚本或自动转账。

示例：商户包含「瑞幸」→ 分类「咖啡」。

## 数据模型

`txn_rules` 表（随 `schema.sql` 创建，旧库由 `migrateExtraColumns` 幂等补齐）：

| 字段 | 说明 |
| --- | --- |
| `id` | 主键 |
| `owner_id` | 规则归属成员；所有读写按登录成员隔离 |
| `name` | 可选名称，最长 40 字 |
| `match_field` | `merchant`（默认，对方+备注）/ `counterparty` / `note` / `category` |
| `keyword` | 包含的关键词，1–50 字；匹配前两侧做 NFKC→小写→空白折叠→去首尾空白 |
| `category` | 命中后写入的分类，1–30 字 |
| `priority` | 数值越大越优先，默认 100，上限 100000 |
| `enabled` | 1 启用 / 0 停用 |
| `hit_count` | 实际应用命中次数 |
| `created_at` / `updated_at` / `deleted_at` | 时间与软删除 |

- 每位成员最多 **20 条**（含停用），第 21 条返回 `409 rule_limit_reached`。
- 无 `merchant` 列时，`match_field='merchant'` 使用 `[counterparty, note]` 以空格拼接后的文本。
- 实际执行按 `priority DESC`、创建顺序升序排序；命中第一条即停止，不级联改写分类。

## HTTP 契约

| 方法与路径 | 用途 |
| --- | --- |
| `GET /api/txn-rules` | 返回本人规则、`limit=20`、已用数量 |
| `POST /api/txn-rules` | 新建，校验字段与上限，返回 201 |
| `PUT` / `PATCH /api/txn-rules/:id` | 部分字段更新（含启停） |
| `DELETE /api/txn-rules/:id` | 软删除本人规则 |
| `POST /api/txn-rules/:id/test` | 用 `sample` 文本试跑单条规则，不改数据 |
| `POST /api/txn-rules/apply?dry_run=true` | 预演或应用规则到本人未分类交易 |

所有接口沿用全局鉴权；不能访问或修改其他成员的规则。

## 自动分类行为

- 在 `sync` 接收交易与 CSV 导入后调用 `applyRulesToTransactions`。
- 仅处理：本人、未删除、`kind='payment'`、分类为空（`NULL` 或纯空白）的交易。
- **已有分类永不覆盖**，停用规则不生效；软删除交易不动。
- `dry_run=true` 只返回将要变更的统计/样本，不写数据库；实际应用更新 `category` 与命中次数、`updated_at`。
- 付款事件、周期记账自带的分类插入不在本规则覆盖范围内，避免重复/意外改分类。分类仍可在 App 交易编辑中修改。

## App 行为

- 入口：我的 → 记账规则（`profile_txn_rules_entry`）→ `TxnRulesPage`。
- 支持查看、创建、启停、删除和试用单条规则，并显示已用数量上限。
- 删除需确认；保存失败会保留输入并提示，不静默丢弃。窄屏/键盘弹出时表单可滚动。
- 纯客户端不保存规则副本，每次向服务端读写；离线时提示失败，不假装保存成功。

## 真实测试

| 命令 | 结果 |
| --- | --- |
| `cd server && npx tsc --noEmit` | exit 0 |
| `cd server && npx tsx scripts/check-txn-rules.mts` | 31 通过 / 0 失败 |
| `cd app && flutter test --no-pub test/txn_rules_test.dart` | 16 例全部通过 |
| 全量 `cd app && flutter test --no-pub` | 862 例通过；全仓 analyze 0 error / 0 warning |

## 边界与待真机项

- 仅子串包含，不支持多条件 AND/OR、正则、金额阈值、按成员或日期限定。
- 已分类交易不会被重新分类；规则不追溯覆盖人工分类。
- 真机需验：中文输入法下备注/关键词输入、窄屏键盘弹出、从交易编辑返回后的分类刷新。
