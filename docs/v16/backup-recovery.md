# 批次 0.9：备份恢复演练 + uploads 覆盖（应用层）

> 实现日期：2026-12-20。范围：`server/src/lib/backup.ts`（新独立模块）、
> `server/scripts/backup-run.mts`（CLI）、`server/scripts/check-backup.mts`（回归脚本），
> 最小接线：`server/src/jobs/backup-schedule.ts`、`server/src/routes/export.ts` 的 `POST /api/admin/backup`、`server/package.json` scripts。
> 历史实现 `server/src/db/backup.ts`、`server/scripts/backup-once.ts`、`server/src/restore.ts`、`server/scripts/check-restore.mts` **未改动**。

## 1. 边界先说清楚

本批只实现**应用层**能力：

- SQLite 一致性快照（`VACUUM INTO`），WAL 模式下包含备份时刻已提交的最新事务；
- `uploads` 目录与数据库**同一批次**复制、逐文件 sha256 写入 `manifest.json`；
- 本地保留策略（默认最近 7 份）、`verifyBackup()` 全量校验、`restoreDrill()` 只读恢复演练（临时目录副本）；
- 进程内每日定时任务与管理员手动接口改用新 runner。

**没有实现**（不得对外声称已实现）：

- **没有引入 Litestream**，没有连续 WAL 复制、按 TXID/时间点恢复（PITR）、LTX 压缩；
- 没有 S3 / MinIO / B2 等远端或异地副本，没有上传加密、没有跨机器复制；
- 没有自动真正的“覆盖线上库”恢复命令：`--drill` 只在系统临时目录验证副本；真正恢复需按 §6 手工停服替换；
- 保留策略只清本地磁盘上的旧批次，不负责离线介质/对象存储的生命周期。

后续演进边界：上生产先落本地持久盘；需要连续复制/PITR 时另接 Litestream（SQLite 部分）并把 `uploads/` 单独同步到 S3/MinIO；本工具产出的目录 + manifest 可继续作为每日可校验的兜底快照。

## 2. 产物结构

每次 `runBackup()` 在备份目录（默认 `server/data/backups`）下先写临时目录 `.lifeos-tmp-<stamp>-<pid>-<rand>/`，完整写完并计算哈希后**原子 rename** 为批次目录；失败会清理临时目录，不留下半截备份。

```
<LIFEOS_BACKUP_DIR>/
  lifeos-YYYYMMDD-HHMMSS/                 # 本地时间；同秒冲突顺延到下一秒，严格保持该命名
    lifeos-YYYYMMDD-HHMMSS.db             # VACUUM INTO 一致性快照（独立单文件，非 WAL 模式；已 quick_check=ok）
    uploads/                              # uploads 源目录的递归副本；空/缺失源也生成空目录
      ...（保持相对路径；0 字节文件保留）
    manifest.json
```

`manifest.json` 字段（实际 schema，示例中的值仅作格式示意）：

```json
{
  "tool": "lifeos-backup",
  "format": 1,
  "created_at": "2026-12-20T10:56:00.000Z",
  "timestamp": "20261220-185600",
  "db": { "file": "lifeos-20261220-185600.db", "size": 0, "sha256": "<64位hex>" },
  "uploads": {
    "dir": "uploads",
    "source_present": true,
    "file_count": 0,
    "total_bytes": 0,
    "files": [{ "path": "nested/a.txt", "size": 0, "sha256": "<64位hex>" }],
    "skipped": [{ "path": "link-out", "reason": "符号链接（不跟随）" }]
  },
  "app": { "name": "@lifeos/server", "version": "0.1.0" },
  "schema": { "user_version": 0, "table_count": 0, "schema_hash": "<64位hex>" }
}
```

- `timestamp` 与批次目录（去掉 `lifeos-` 前缀）及 db 文件名一致；`created_at` 为真实 UTC 创建时间。
- `uploads.files` 按相对路径排序，仅常规文件；符号链接/junction/非常规文件进入 `skipped`，**不跟随**。
- `app` 取自 `server/package.json`；`schema` 取自快照的 `PRAGMA user_version`、非系统表数量及表定义哈希。
- `uploads.source_present=false` 表示源 uploads 目录不存在（仍生成空的 `uploads/`）。

## 3. 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `LIFEOS_DB_PATH` | 回退 `DB_PATH`，再缺省 `<server>/data/lifeos.db` | 源数据库路径 |
| `LIFEOS_UPLOADS_DIR` | `<数据库所在目录>/uploads`（默认 `server/data/uploads`） | 源 uploads 目录 |
| `LIFEOS_BACKUP_DIR` | `<server>/data/backups`（不依赖当前工作目录） | 备份输出目录 |
| `LIFEOS_BACKUP_KEEP` | `7` | 保留最近多少份**本工具批次**；必须是正整数 |

说明：新工具不读取历史的 `BACKUP_DIR` / `BACKUP_KEEP`（旧实现默认保留 14 份）；两套产物命名不冲突，旧备份不会被新保留策略清理。CLI 会加载 `server/.env`，但不覆盖进程中已显式设置的变量；服务内定时任务沿用服务进程环境。

## 4. 命令

在 `D:\AI AL\lifeos\server` 下执行（`npm run ...` 等价于下列 `npx tsx ...`）：

```powershell
# 立即备份（DB 快照 + uploads + manifest + 保留清理）
npx tsx scripts/backup-run.mts --run [--json]

# 校验（参数可为 manifest.json 或整个批次目录；只读）
npx tsx scripts/backup-run.mts --verify <manifest.json|备份批次目录> [--json]

# 恢复演练（只读备份；缺省或 latest 取最新一份；stdout 始终是 JSON 报告）
npx tsx scripts/backup-run.mts --drill [备份批次目录|manifest.json|latest] [--json]

# 只读列出新格式备份批次（不创建目录、不写文件；旧格式文件不会列出）
npx tsx scripts/backup-run.mts --list [--json]
```

`package.json` 新增：`backup:run`、`backup:verify`、`backup:drill`、`backup:list`、`check:backup`。旧 `db:backup`（`scripts/backup-once.ts` → 旧 `src/db/backup.ts`）保留不动。

退出码：`0` 成功；`1` 备份/校验/演练失败（stderr 中文错误，`--verify` 非 JSON 模式列出逐条原因）；`2` 参数错误（缺动作、未知参数、多动作、`--verify` 缺路径）。`--json` 时 stdout 保持合法 JSON。

### CLI 行为

- `--run`：失败抛中文错误（如“源数据库不存在”“备份快照 quick_check 未通过”）；保留清理失败时备份已生成，返回 `prune_error` 且退出码 1。
- `--verify`：逐项比对 manifest 中 `db.file`、`db.size`、`db.sha256`、`uploads.files[].size/sha256`、缺失/多出的 uploads 文件、manifest 字段结构与路径穿越；任何不一致 `ok=false`。
- `--drill`：先做 `verifyBackup`，再把 db 与 uploads 复制到 `os.tmpdir()/lifeos-drill-*`，打开**临时副本**执行 `PRAGMA integrity_check`、`PRAGMA foreign_key_check`、`KEY_TABLES` 行数统计、恢复副本 uploads 哈希核对，最后清理临时目录。校验失败直接中止演练。
- `--list`：只读扫描备份目录；不存在的目录返回空数组且不创建。

## 5. 保留策略

- `runBackup()` 成功 rename 后调用 `pruneBackups(backupDir, keep)`，按批次名倒序保留最新 `keep` 份（默认 7）。
- 只处理**同时满足**以下条件的目录：目录名严格匹配 `^lifeos-\d{8}-\d{6}$`，且目录内 `manifest.json` 可解析、`tool === "lifeos-backup"` 且 `format === 1`；删除前再次确认归属。
- 以下一律不碰：普通文件、`.lifeos-tmp-*` 临时目录、旧格式 `lifeos-*.db` / `*-uploads.tar.gz`、带后缀的目录、没有 manifest 或 manifest 属于其他工具的目录、其他任意文件/目录。
- 若某批次 manifest 损坏，它不会被当作“本工具备份”清理（保守保留，需要人工处理）；`--list` 会把匹配模式但 manifest 无效的目录标出来。

## 6. 恢复步骤

### 6.1 恢复演练（随时可做，不动线上数据）

```powershell
cd "D:\AI AL\lifeos\server"
npx tsx scripts/backup-run.mts --drill latest
# 或指定某份：npx tsx scripts/backup-run.mts --drill data\backups\lifeos-YYYYMMDD-HHMMSS
```

报告 JSON 关键字段：`ok`、`verify.{ok,errors}`、`db.{integrity_check,integrity_ok,foreign_key_check_rows,foreign_key_violations,row_counts,key_tables,missing_key_tables}`、`uploads.{file_count,total_bytes,matched,mismatches}`、`temp_dir_cleaned`、`errors`。关键业务表检查名单：`members, transactions, payment_events, todos, subscriptions, assets, budgets, medications, medication_logs, family_photos, report_snapshots`（旧库不存在的表记入 `missing_key_tables`，不判为损坏）。

### 6.2 真正恢复（手工、先停服；本批未提供自动覆盖命令）

1. 先跑 `--verify` 与 `--drill` 确认目标批次可用；
2. **停止 LifeOS 服务/容器**，确保没有连接在写数据库；
3. 把现有 `lifeos.db`、`lifeos.db-wal`、`lifeos.db-shm`（以及现有 `uploads/`）整体改名保留为回滚备份；
4. 将 `<批次>/lifeos-YYYYMMDD-HHMMSS.db` 复制为目标 `lifeos.db`（Docker 内按数据卷实际路径）；不要保留旧库的 `-wal/-shm` 与新库混用；
5. 将 `<批次>/uploads/` 的内容同步到目标 `uploads/`（如 Windows `robocopy <批次>\uploads <数据目录>\uploads /MIR`）；
6. 启动服务，检查登录、首页、账目附件访问；如有异常用第 3 步的旧文件回滚。

旧 `server/src/restore.ts`（`node dist/restore.js --backup ...`）仍只识别旧 `.db + -uploads.tar.gz` / 单文件 bundle 格式，不识别新批次目录，本批未集成。

## 7. 调度

- **服务内定时任务**（已有）：`server/src/jobs/backup-schedule.ts` 保持每日 `0 3 * * *`，回调已从旧 `backupDb()` 改为 `runBackup()`，日志输出 manifest 路径、db 字节数、uploads 文件数/字节数、清理旧备份数量。服务进程不在运行时不会触发。
- **管理员手动接口**：`POST /api/admin/backup` 已改为 `runBackup()`，响应保持 `ok/file/size_bytes/created_at`，新增 `manifest/uploads_files/uploads_bytes`。普通成员仍 403。
- **系统级调度（可选，文档提供、本次未在本机注册任务）**：与进程内 cron 二选一，或错开时间。

Windows 任务计划（PowerShell，管理员执行；按实际仓库路径调整）：

```powershell
$action  = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument '/c cd /d "D:\AI AL\lifeos\server" && npx tsx scripts/backup-run.mts --run >> "D:\AI AL\lifeos\server\data\backup-task.log" 2>&1'
$trigger = New-ScheduledTaskTrigger -Daily -At 03:30
Register-ScheduledTask -TaskName 'LifeOS-Backup' -Action $action -Trigger $trigger -Description 'LifeOS daily local backup'
```

Linux cron：

```cron
30 3 * * * cd /path/to/lifeos/server && npx tsx scripts/backup-run.mts --run >> /var/log/lifeos-backup.log 2>&1
```

## 8. 测试与实际结果（2026-12-20，本机 Windows）

所有测试只在 `os.tmpdir()/lifeos-check-backup-*` 创建临时数据库/uploads/备份，结束后删除；脚本开头校验临时目录不在 `server/data` 内。**没有对真实 `server/data/lifeos.db` 执行 `--run`/`--verify`/`--drill`，没有修改真实数据库、真实 uploads 或旧备份文件。**

| 命令（工作目录 `D:\AI AL\lifeos\server`） | 实际结果 |
| --- | --- |
| `npx tsx scripts/check-backup.mts` | 退出码 `0`；输出 `总计 63 项，通过 63 项，失败 0 项` |
| `npx tsc --noEmit` | 退出码 `2`；新文件 `src/lib/backup.ts`、`src/jobs/backup-schedule.ts`、`src/routes/export.ts` 无报错；仅有并行修改中的 `src/lib/anniversaries.ts(527,34)` 的既有类型错误 `TS2345`（`calendar_type` 可能为 `undefined`），不属于本批文件，未改动 |
| `npx tsx scripts/backup-run.mts --list --json`（真实默认目录，只读） | 退出码 `0`；输出 `[]`；运行前后 `server/data` 直接子项的 名称/大小/最后写入时间 完全一致（`DATA_DIR_UNCHANGED`），未创建新格式备份；旧格式备份仍原样保留在 `server/data/backups` |

`check-backup.mts` 实际通过的覆盖点（63 项）：

- 默认配置：`LIFEOS_BACKUP_KEEP` 缺省 7、备份目录 `server/data/backups`、uploads 默认与库同级；非法 `keep=0` 被拒绝；
- 源库以 WAL 模式打开、写连接保持打开且 `-wal` 非空（`wal_autocheckpoint=0`）时备份：快照内读到 `transactions=2`、`tx-2=30 income`、`todos` 中文标题；快照非 WAL 单文件；`manifest.db` 大小/sha256 一致；`app/schema` 信息可读；
- uploads 含嵌套目录、中文文件名、空格、0 字节文件：清单路径/大小/sha256 与源逐字节一致；本机创建的目录 junction（`link-out`）被跳过且外部 `secret.txt` 未进入备份；
- 同秒连续两次备份生成两个不同批次且互不覆盖；
- 篡改副本 db 字节（同大小）→ `sha256` 报错；追加字节 → 大小不一致报错；篡改 uploads 内容 → sha256 报错；删除 uploads 空文件 → 缺少文件报错；新增未记录文件 → 多出文件报错；`manifest.db.file=../escape.db` → 文件名非法；均 `ok=false`；
- `restoreDrill` 成功：`integrity_check=ok`、`foreign_key_check` 0 行、`members=1/transactions=2/todos=1`、`KEY_TABLES` 全部列出、uploads 恢复副本哈希匹配、临时目录已清理、备份目录与 db sha256 前后不变；`latest` 选中最新批次；被篡改备份被拒绝（不打开损坏副本）；无备份时中文报错；
- 保留策略：在独立临时目录造 10 个本工具假批次，`pruneBackups(dir, 7)` 删掉最旧 3 个、保留最新 7 个；干扰项（`notes.txt`、旧格式 `.db`/`-uploads.tar.gz`、无 manifest 的同模式目录、其他工具 manifest 目录、带 `-manual` 后缀目录、`photos/`、`.lifeos-tmp-stale`、同名普通文件）内容/存在性全部不变；`pruneBackups` 读 env `LIFEOS_BACKUP_KEEP`；真实 `runBackup(keep=2)` 连续 3 次只留最新 2 份且都可 verify；备份后无 `.lifeos-tmp-*` 残留；
- 同路径拒绝：`snapshotDatabase(src, src)`、带 `.` 的等价格式、`runBackup` 备份目录=数据库文件均拒绝；备份目录位于 uploads 内拒绝且不创建目录；源库不存在中文报错；空 uploads 与缺失 uploads 均生成空 `uploads/` 目录并可 verify/drill；
- CLI 子进程：`--list --json`（2 份、文件清单/mtime 不变）、`--list --json` 对不存在目录输出 `[]` 且不创建目录、`--verify` 成功退出 0 / 篡改退出 1 且 stderr 含中文 sha256 错误、`--drill` 指定/缺省/篡改（退出 0/0/1，stdout JSON 报告）、`--run --json`（2 个 uploads 文件、新批次可 verify）、参数错误与多动作退出 2、`--help` 退出 0、`--list` 人类可读输出。

**已验证 / 未验证**

- 已验证：上述临时目录的 WAL 快照一致性、uploads 覆盖与 manifest 哈希、保留策略、篡改检测、恢复演练、CLI 退出码与只读 `--list`；`tsx` 实际执行新 CLI 与检查脚本成功。
- 未验证/未执行：对真实 `server/data/lifeos.db` 的真实备份（按任务要求禁止触碰真实库）；真实生产恢复；Windows 任务计划/Linux cron 的实际注册与触发；服务进程内 cron 在真实服务生命周期中的运行（仅编译/tsc 检查接线）；跨机器/断网恢复；Litestream/S3/MinIO（未实现）；真 symlink 文件（本机只验证了目录 junction；普通文件 symlink 与 junction 走同一 `lstat().isSymbolicLink()` 分支）。

## 9. 改动文件清单

新增：

- `D:\AI AL\lifeos\server\src\lib\backup.ts` — 新备份库（快照、uploads 复制、manifest、verify、prune、list、restoreDrill）
- `D:\AI AL\lifeos\server\scripts\backup-run.mts` — CLI
- `D:\AI AL\lifeos\server\scripts\check-backup.mts` — 回归脚本
- `D:\AI AL\lifeos\docs\v16\backup-recovery.md` — 本文档

最小修改：

- `D:\AI AL\lifeos\server\src\jobs\backup-schedule.ts` — 每日 03:00 回调改用 `runBackup()`
- `D:\AI AL\lifeos\server\src\routes\export.ts` — `POST /api/admin/backup` 改用 `runBackup()`，移除仅该路由使用的 `statSync`/`basename`/旧 `backupDb` 导入，响应兼容并附加 manifest 信息
- `D:\AI AL\lifeos\server\package.json` — 新增 `backup:run` / `backup:verify` / `backup:drill` / `backup:list` / `check:backup`
