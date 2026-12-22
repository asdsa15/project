# LifeOS v2.2 实施契约（本机备份 / 长辈模式 / 交互与数据质量 / 正式内测签名）

基线：v2.1.0（Android 2.1.0+20 / 服务端 2.1.0）；目标：Android 2.2.0+21 / 服务端 2.2.0（服务端仅版本与 changelog）。
依据：[优化总方案 §10](../../../docs/01-当前方案/LifeOS-优化总方案-合并版.md)（独立 P0 换签/迁移前导出导入、P1 交互收尾与数据质量、P2 分人展示与守护）、[v2.1 契约](../v21/CONTRACT.md)。逐项结果见 [release/2.2.0/部署与验收.md](../../release/2.2.0/部署与验收.md)。

## 1. 正式签名（§12）
- 密钥位于仓库外受限目录：`C:/Users/asus/.lifeos-signing/lifeos-release.p12`（PKCS12，别名 `lifeos-release`，RSA 4096，有效期 12000 天，需离线 + 异地加密备份）。
- 构建配置 `app/android/key.properties`（未跟踪、已 gitignore）提供绝对 `storeFile`、storePassword、keyAlias、keyPassword；`app/android/app/build.gradle.kts` 仅在其存在时绑定 release 签名，缺失时由 `gradle.taskGraph.whenReady` 抛 `GradleException` 阻止含 `Release` 的任务（**禁止回退 debug**），debug 构建不受影响。
- 新证书 SHA-256：`fc84878f4a5d04779e41dd6b694c8495223a2412a503dc11868348c141110bb7`（DN `CN=LifeOS, OU=Family, O=LifeOS, L=Chengdu, ST=Sichuan, C=CN`）。
- 版本码链：旧调试签名最高 2.1.0+20 → 旧签过渡版 2.2.0+21（调试证书，归档 `old-signed-transition-21/`，供旧签设备覆盖后导出本机备份）→ 新签首版 2.2.0+22（归档 `new-signed-first-22/`）→ 新签覆盖验证/最终版 2.2.0+23。分架构包沿用 `force-version-code-ignoring-abi=true`。
- 换签路线：§12.4 备份→卸载→新签安装→重连→导入对账（不走 v3 轮换）。

## 2. 本机完整备份与恢复（独立 P0）
- 模块：`backup_checksum.dart`（纯 Dart SHA-256 与信封校验）、`backup_models.dart`、`local_backup_service.dart`、AppState `captureLocalBackupSnapshot` / `restoreLocalBackup` / `reconcileRestoredQueues` / `waitForLocalQuiescence`、`api_client.getResourceRow(resource,id)`、`backup_export_page.dart` 新增区。
- 信封：`{format:'lifeos_local_backup', format_version:1, exported_at, checksum:{algorithm:'sha256', value, bytes}, data:{...}}`；`value = sha256(jsonEncode(data))`。
- `data`：`app`、`server:{url,instance,auth_required:true}`、`account:{member_id,scope_key}`、`version_manifest`（备份格式、本地库 schema 2、开关、游标、计数、发件箱/聊天摘要）、`snapshot`（in_flight、dataChangeTick、lastSyncTime、outbox 计数、指纹）、`settings`（白名单非密钥设备偏好：主题/字号/场景/地区/首页 `home_*`/功能 `feature_*`/`toggle_*`/`elder_*` 等；显式排除 `api_key`、管理员密钥库、令牌等）、`scoped_prefs`（当前作用域缓存 key）、`outbox`（结构化 entries）、`chat_queue`、`chat_drafts`、`media`（未同步聊天附件 base64，24 MiB 上限，超出列 `media_skipped`）。不导出 `api_key`、`admin_key_vault`、LLM/令牌类敏感字段。
- 目录：`getExternalStorageDirectory()/LifeOSBackups/`（回退 `getApplicationDocumentsDirectory()`），文件名 `lifeos_local_backup_<yyyyMMdd_HHmmss>.json`。
- 恢复：忙（同步/发件箱）拒绝；设置可恢复但 `server_url/api_key` 不覆盖；业务数据仅在账号作用域一致或当前未确认身份时恢复，否则 `accountMismatch` 仅恢复设置；发件箱/聊天队列/草稿按实体合并（本机较新条目优先，备份独有条目补入）；媒体只写入应用专属媒体目录并重写路径，越界/`..` 路径跳过或重建；同账号不同实例清空恢复的同步游标待全量重建。
- 对账（`reconcileRestoredQueues`）：发件箱 upsert 服务端已有相同行 → 丢弃不重发；缺失/已删 → 保留补发；不同 → 标记 failed 冲突；删除 404/已删 → 丢弃，仍活跃 → 保留删除；聊天待发服务端已有匹配 → 出队不重发，404 → 保留，不同 → 标记 rejected/failed 不重发；离线/未确认返回 `deferredOffline` 保留队列。随后 `syncAll` + `flushOutbox(includeFailed:false)` + 聊天补发。
- 界面：导出、刷新列表、文件详情/校验标签、预览确认（清单、账号匹配、恢复说明）、按路径导入、结果（设置/缓存/队列/草稿/附件/对账计数）。

## 3. 长辈简洁首页（P2）
- `elder_mode_store.dart`：`ElderModeStore.instance` / `forTest([prefs])`；prefs `elder_mode_enabled_v1`、`elder_emergency_contacts_v1`（`[{name,phone}]`，手机号规范化 5–20 位、仅数字/前导 `+`/`-`/空格）；`load/setEnabled/contacts/addContact/removeContact/updateContact`。
- `elder_home_view.dart`：大字号单列滚动页（问候+姓名、日期+农历/节气+地区、今天要做什么≤3 条可勾选可撤销、家里消息最新 2 条、本月已确认支出、记一笔/添待办/拍一拍识图/问 AI、一键联系 `tel:`（可注入 `ElderHomeView.urlLauncher`）、语音「说一句话」复用 `VoiceInputService`/`SpeechEngine` 识别后确认「加为待办」、底部联系家人/去设置）。只读 AppState 既有权限过滤数据。
- `today_page.dart`：`_ElderModeHost` 按开关在 `ElderHomeView` 与标准 `HomeView` 间切换；关闭即恢复标准首页。
- 设置：`appearance_home_settings_page.dart` 新增「长辈简洁首页」开关与紧急联系人管理；`settings_search_page.dart` 新增可搜索入口。

## 4. 交互收尾与数据质量（P1）
- ActionPage 主按钮随 Tab 绑定并长按弹出快捷动作；记账页常驻记一笔/待核对/搜索（`ledgerTransactionMatchesQuery`）与低频「工具」菜单；FamilyPage 主按钮随订阅/证件 Tab 绑定并支持长按；FamilyHubPage 补长按备选及入口排序 `family_hub_order_v1`（`normalizeFamilyHubOrder`）。
- `bill_import_page.dart`：预览去重/冲突/文件内重复单号/错误提示；结果卡 `parseBillImportResultView` 解释重复跳过、错误行、支付事件计数。
- `admin_console_page.dart`：`kAnnouncementTemplates` / `announcementTemplateById`（维护通知/重要提醒/活动通知/空白）填充并保留实时预览。
- ActionPage 待核对确认 SnackBar 撤销（`saveTransaction(id, confirm_status:'pending')`）；`AutoRecordGuidePage` 可选 `state` 展示最近自动记账核验区（「这不是账单」）。支付事件忽略/入账暂无服务端回退接口。

## 5. 同步指标与验证
- AppState `lastSyncMetrics`：`started_at, duration_ms, transport('batch'|'legacy_scheduled'|'legacy_batches'), rounds, resources_ok, resources_failed, deferred_count, failed_resources(≤35), outbox_flushed, batch_requests, locally_saved_resources`；每轮结束输出 `debugPrint('[sync-metrics] <json>')`（不含密钥/正文/姓名）；诊断页展示最近同步指标。
- 新增测试：`backup_checksum_v22_test.dart`（5）、`local_backup_v22_test.dart`（10）、`sync_metrics_v22_test.dart`（4）、`elder_mode_v22_test.dart`（17）、`quality_v22_test.dart`（16）。
