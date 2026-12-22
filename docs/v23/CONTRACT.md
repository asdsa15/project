# LifeOS v2.3 实施契约（§13 单人维护/上云 + §10.2–10.6 剩余功能）

基线：v2.2.0+23（正式签名）；目标：Android 2.3.0+24 / 服务端 2.3.0（同一正式密钥，版本码链 23→24）。
依据：[优化总方案](../../../docs/01-当前方案/LifeOS-优化总方案-合并版.md) §13、§10、§14；发布结果见 [release/2.3.0/部署与验收.md](../../release/2.3.0/部署与验收.md)。

## 1. §13.1 备份恢复与 §13.4 监控（服务端）
- `restore.ts` 支持配对 `.db`+uploads、单文件 `.tar.gz`、定时批次目录/manifest；`verifyBackup` 校验工具/版本/路径/大小/SHA-256；DB+uploads 暂存后校验关键表/附件数量，缺失附件整套失败（`--skip-uploads`/`--db-only` 显式跳过）；失败成对回滚（`*.pre-restore-*` 保留）。
- 环境变量统一：`LIFEOS_DB_PATH`、`LIFEOS_UPLOADS_DIR`、`LIFEOS_BACKUP_DIR`（兼容 `DB_PATH`/`UPLOAD_DIR`/`BACKUP_DIR`）；有效保留份数 `LIFEOS_BACKUP_KEEP > BACKUP_KEEP > 7`（默认配置不缩减已有 14 份）；定时 `Asia/Shanghai 03:00`；`GET /api/admin/backup` 返回有效 keep/来源、目录、最近校验备份、下次运行/时区、份数。
- `install.sh` DB-only 升级前快照 + 新 dist 预检；`rollback.sh` 默认程序回滚，`--restore-data` 才恢复 DB（先保存当前副本）；脚本：`scripts/backup-offsite.mts`（restic daily/weekly/monthly，dry-run/check/drill/test-alert，未就绪退出码 3）、`scripts/check-backup-paths.mts`、`check-rollback-separation.mts`。
- `/healthz` 仅 `{status,time}`；管理员 `GET /api/diagnostics/health` 含 `diagnostics` 聚合；查询令牌日志脱敏；`scripts/monitor-probe.mts`（健康 3 连败/磁盘 >85% 增长/备份与异地超时、冷却合并、恢复一次、webhook/nTFY/sendmail、`--test`）；`telemetry.ts` 可选 OTLP/GlitchTip（默认关闭、超时/熔断）与 `GET /metrics`（`METRICS_TOKEN` 或回环）。环境变量：`SEARXNG_URL/SEARXNG_API_KEY`、`JINA_READER_API_KEY`、`FIRECRAWL_*`、`OTEL_EXPORTER_OTLP_ENDPOINT`、`GLITCHTIP_DSN/SENTRY_DSN`、`METRICS_TOKEN`、`RESTIC_REPOSITORY/RESTIC_PASSWORD_FILE`、`MONITOR_*` 等。

## 2. §13.2 诊断/异常/报障（客户端）
- `diagnostics_models.dart`：`ResourceSyncDiagnostic`（last attempt/success、状态、脱敏错误码、待发/最老等待）、`sanitizeSyncError`。
- `operation_trace.dart`：最近 20 次操作（queue/http/merge/notify）与 `X-Operation-Id`；`api_metrics.dart` 关联 request/operation id。
- `error_log_store.dart`：`FlutterError.onError`/`PlatformDispatcher.onError`/`runZonedGuarded` 捕获、去重（类型+首帧）、最多 50 条、栈/URL/密钥/长数字脱敏；`SessionExitTracker` 标记未知退出；`ErrorRouteObserver`。
- `feedback_service.dart` / `feedback_page.dart`：分类 11 种映射意见箱 4 类、白名单元数据、脱敏、离线 JSON 导出到 `LifeOSFeedback/`、故障单 Markdown 模板（五分钟定位清单）、可选发送家庭意见箱（默认关，失败保留本地不重试）。
- 诊断页：失败优先、数据体检、逐资源、操作轨迹、异常记录、反馈预填；保留地址探测/指标/开关/分区。

## 3. §13.3 健康中心/提权/审计 与 §13.5 周报
- 服务端模块：`lib/elevation.ts`（`ELEVATION_PURPOSES`=diagnostics/audit/backup/vault/members/announcements/sources/weekly/restore；`X-Elevation-Id`；`ttl_minutes` 1–30 默认 30；`confirm_api_key` 校验；撤销 `DELETE`、结束 `POST /end` 返回 `summary_md`）、`lib/audit.ts`（`admin_audit_log`，脱敏，`GET /api/admin/audit` 与需提权 `export?format=md|json`）、`lib/admin-diagnostics.ts`（聚合 + 确定性只读问答 `POST /api/admin/diagnostics/ask` 需提权 diagnostics）、`lib/weekly-maintenance.ts`（`family_feedback`、`maintenance_reports`、`maintenance_settings`；`POST /api/admin/maintenance/weekly/run {week_start?, useAi?}`，useAi 需提权 weekly；`PATCH /settings {paused}`、`POST /:id/review {status?, notes?}`、`GET /:id/export?format=md|json`；CLI `scripts/weekly-report.mts`）、`lib/feature-experiments.ts`（`off/self/selected/family`；`FEATURE_EXPERIMENT_IDS`=sources.fetch/ai.web/search.external/briefing.external/offsite/weekly_ai；`GET /api/features/experiments`、`PUT /api/admin/features/:id/experiment`）。
- 客户端：`admin_ops_service.dart`（严格对齐服务端字段/枚举/纯文本导出解析）、`admin_elevation_page.dart`/`admin_audit_page.dart`/`admin_diagnostics_page.dart`/`admin_weekly_report_page.dart`、`family_feedback_inbox_page.dart`、`server_backup_status_card.dart`；`admin_console_page.dart` 新增「提权与运维」Tab 与实验范围；`health_center_page.dart`/`health_center.dart` 成员数据体检（积压 >30 分钟警告、>2 小时或失败升级、备份未知/失败分列）；`feedback_page.dart` 意见箱开关；`profile_page.dart`/`settings_search_page.dart` 入口。

## 4. §10.2 搜索与来源 / §10.3 AI
- 服务端：`search-providers.ts`（SearXNG 适配/回退、域名/时间/去重/超时、正文提取适配与 SSRF 守卫、`summary_only/degraded`）、`source-registry.ts`/`routes/sources.ts`（表 + CRUD/import/test/enable/disable/priority/integrations/vertical/authorized）、`authorized-import.ts`/`routes/import.ts`、`source-cards.ts` 与 `citations.ts` 核实字段/如何核实指引；`ai-capabilities.ts`/`routes/ai.ts`（五模式 auto/quick/direct/agent/web/research/pure、三档 `constraint_level`、档位 `context_tier short|medium|long|max|1m`、`context_usage` 元数据、纯模型披露）、`persona.ts`/`routes/persona.ts`（模板学习/面试/财务/健康/效率/监督/陪伴、1200/2000 限制、角色绑定、导入导出、调整提案预览）、`routes/actions.ts`（批次分组/去重/部分失败重试/撤销）。
- 客户端：`ai_modes.dart`/`ai_sources.dart`/`ai_actions.dart`、`ai_chat_page.dart`（5 模式条、约束/档位选择与切档重答、本轮元数据/用量/纯模型说明、来源卡与核实徽标、复合任务逐项选择/失败重试/撤销）、`persona_service.dart`/`persona_settings_page.dart`、`search_service.dart`/`global_search_page.dart`、`source_registry_service.dart`/`sources_management_page.dart`。

## 5. §10.4 人群功能 / §10.5 足迹 / §10.1 收尾
- 人群（本地优先 `pop_v1_<scope>_<member>`，前缀 `pop_` 纳入本机备份）：`population_store.dart`/`population_utils.dart`、`course_materials_page.dart`、`mistake_book_page.dart`、`student_schedule_page.dart`、`work_reminders_page.dart`、`handover_notes_page.dart`；车辆违章手工登记（vehicles_page）、到期交接（rental/insurance/vehicle/subscription）、`life_planner_service.dart` proactive hints、`feature_catalog.dart` 条目、设置搜索入口。
- 足迹：`travel_city_marks.dart`（省市下钻/来源说明）、`travel_family_stats.dart`（同行去重/估算标注）、`travel_film.dart`/`annual_film_exporter.dart`/`travel_annual_review_page.dart`（年度回顾分镜 PNG 帧 + storyboard.json + 长图；无 MP4 编码器边界）、`travel_globe_view.dart`（纯 Flutter 3D 地球与回退）、travel_page 回忆按可见行程过滤。
- §10.1：首页农历第二行/语义尺寸/真实可见卡预算、模式徽标/预览/独立开关（长辈大字/极简/语音优先/一键联系）、家庭入口按人排序显隐（`family_entries_v1_<memberId>`）与主次结构、公告模板扩展/过期收起/未读再提醒、管理端已读人数。

## 6. 测试与验收基线
- Flutter 全量 **2249 项通过**（analyze 0 error/0 warning，330 info）；服务端 `npm test` **165 项通过**、`verify 107/107`、`check-sync 78/78`、`check-sync-pull 22/22`、`check-admin-rbac 33/33`、`check-backup 63/63`、`check-restore 34/34`、`check-admin-ops 9/9`、`check-announcements 23/23`、`check-v18-search 73/73`、`check-v18-ai-tools 196/196`、`check-persona 35/35` 等。
- 版本：`deploy/versions.py` 已适配 `server/src/app.ts` 的 `const APP_VERSION` 单一常量；`check-version-align.mts` 同步支持。
