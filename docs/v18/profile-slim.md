# LifeOS v1.8 §2.5E-2「我的（ProfilePage）」彻底瘦身 — 交付日志

> 代理：`profile-slim`　｜　日期：2026-12-20　｜　状态：完成（未 commit）

## 1. 结果一句话

`ProfilePage` 从 1513 行 / 十余个内联区块收敛为**单屏可看完的 3 个区块**：个人名片卡（1）+ 核心个人设置（4 行）+ 系统与数据（3 行）；内联 URL / API Key / 邀请码 / 成员长表单、主题色 / 字号 / 首页偏好、共享与厨房开关、Persona / AI 设置、提醒 / 权限 / 支付监听 / 规则、备份导出、版本与同步诊断全部迁入 7 个二级页；所有原有功能仍可达（对照表见 §5），旧 `ValueKey` 字符串全部保留在对应二级页或新一级入口上。

- 一级页：`app/lib/pages/profile_page.dart`（约 470 行，对外 still `ProfilePage({required state, kitchenFlag, onOpenLlmAdmin})`）
- 二级页目录：`app/lib/pages/settings/`（新建，8 个文件）
- 新测试：`app/test/profile_v18_test.dart`（13 个用例）
- 未改动任何受保护文件（`main.dart`、`tokens.dart`、`app_state.dart`、`api_client.dart`、`home_view.dart`、`ai_chat_page.dart`、`travel_page.dart`、`chat widgets`、`pubspec.yaml` 均零改动）；**无需 patch-request**。

## 2. 改动文件总清单

### 2.1 生产代码（新建）

| 文件 | 类 | 说明 |
|---|---|---|
| `app/lib/pages/settings/settings_ui.dart` | `SettingsScaffold` / `SettingsSectionLabel` / `SettingsCard` / `SettingsRow` / `SettingsNote` | 二级页共用骨架：统一 AppBar、ListView（`AlwaysScrollableScrollPhysics` + `keyboardDismissBehavior: onDrag`）、分组小字灰标题、紧凑卡片与 4 段式入口行（图标+标题+摘要+右箭头） |
| `app/lib/pages/settings/connection_and_account_page.dart` | `ConnectionAndAccountPage` | 「账号与家庭成员管理」：名片卡 / 服务器连接与切换行 进入 |
| `app/lib/pages/settings/appearance_home_settings_page.dart` | `AppearanceHomeSettingsPage` | 「外观与首页」 |
| `app/lib/pages/settings/privacy_sharing_settings_page.dart` | `PrivacySharingSettingsPage` | 「家庭共享与隐私」（含厨房显示开关、证件与敏感资料保险箱） |
| `app/lib/pages/settings/ai_assistant_settings_page.dart` | `AiAssistantSettingsPage` | 「AI 助手与记忆」（含管理员 LLM 路由占位） |
| `app/lib/pages/settings/reminder_autorecord_settings_page.dart` | `ReminderAutorecordSettingsPage` | 「提醒与自动记账」 |
| `app/lib/pages/settings/backup_export_page.dart` | `BackupExportPage` | 「数据备份与导出」 |
| `app/lib/pages/settings/version_sync_diagnostics_page.dart` | `VersionSyncDiagnosticsPage` | 「版本与同步诊断」 |

### 2.2 生产代码（修改）

| 文件 | 改动 |
|---|---|
| `app/lib/pages/profile_page.dart` | 整体重写为 3 区块瘦身版；新增可选 `onOpenLlmAdmin` 回调（默认 null，见 §7）；`_ProfilePageState` 增加 `didUpdateWidget` 以在宿主替换 `state` / `kitchenFlag` 时迁移监听 |

### 2.3 测试（新建 / 修改，均已获 lead 批准）

| 文件 | 类型 | 改动摘要 |
|---|---|---|
| `app/test/profile_v18_test.dart` | 新建 | 13 个用例（见 §6） |
| `app/test/profile_v17_test.dart` | 最小更新（scope 内） | 仅改导航与「已移出一级页」断言：移除未用的 `dart:io`，新增 `_openAppearance` helper；置顶入口测试改为「一级页 3 区块 + 进入外观与首页二级页验证 home card / prefs / week 入口与主题标题位于其下 → 返回 → 进 AI 二级页验证 persona 入口」；v1.7 新工具测试改为断言工具 key 已移出一级页（不再依赖页面文件是否存在）；周视图与 AppStateRegistry 两个用例先进入外观与首页二级页再走原断言。偏好页交互 / 保存 / 迁移断言原样保留 |
| `app/test/decor_actions_test.dart` | 最小导航更新（lead 批准） | 「字号与场景模式」用例：pump `ProfilePage` 后先 `ensureVisible + tap` `profile_v18_appearance_row` 进「外观与首页」再走原 ChoiceChip / 恢复标准 / 写偏好断言；「切换账号」用例：先 tap `profile_v18_connection_row` 进「账号与家庭成员管理」并断言该页标题，再走原 `OutlinedButton('切换账号')` 断言 |
| `app/test/kitchen_feature_flag_test.dart` | 最小导航更新（lead 批准） | 两个 `ProfilePage` widget 用例：pump 后先 tap `profile_v18_privacy_row` 进「家庭共享与隐私」，原 `profile_kitchen_feature_switch` 的标题 / 副标题 / 切换 / 持久化 / SnackBar / 失败回退断言全部原样保留 |
| `app/test/ai_assistant_test.dart` | 最小导航更新（lead 批准） | 「我的页『AI 助手设置』入口」用例：pump `ProfilePage` 后先 tap `profile_v18_ai_row` 进「AI 助手与记忆」，再走原 `find.text('AI 助手设置')` → 设置页与 `getSettingsCalls == 1` 断言 |

> 未改动其它任何测试文件。仅 5 个测试文件 import `profile_page.dart`（上述 4 个 + 新建的 `profile_v18_test.dart`）；`app_drawer_v18_test.dart` 的「我的」用例使用自有 `_DrawerHost` fake，不 pump 真实 `ProfilePage`，不受影响。

## 3. 一级页（`ProfilePage`）最终结构

`Scaffold(appBar: '我的')` → `ListView(key: 'profile_v18_root_list')`，仅 3 个 `Card`：

**区块 1 — 个人名片卡**（`profile_v18_account_card`，整卡 `InkWell` → `ConnectionAndAccountPage`）
- 头像：当前成员姓名首字圆形徽标（无姓名时为人像图标）；昵称（`currentMember['name']`，缺失时「未连接账号」/「LifeOS 用户」）；
- 家庭角色胶囊：「管理员」(`state.isAdmin` 且有成员) / 「家庭成员」/「未连接」；
- 在线 / 同步状态圆点 + 一行文字（`profile_v18_sync_status`）：未连接 → `未连接 · 点此配置服务器与个人 Key`；同步中 → `同步中…`；有失败发件箱 → `N 项待重试 · 点此查看同步诊断`（警示色）；有 pending → `N 项待同步`；有 `lastSyncTime` → `在线 · 已同步 HH:mm`（成功色）；否则 `在线 · 等待首次同步`。

**区块 2 — 「个人设置」**（`SettingsSectionLabel('个人设置')` + `SettingsCard(key: 'profile_v18_core_section')`，4 个 `SettingsRow`：图标 + 标题 + 一句话当前摘要 + 右箭头，无 ListTile / 无副标题堆叠）

| key | 标题 | 动态摘要 | 进入 |
|---|---|---|---|
| `profile_v18_appearance_row` | 外观与首页 | `{主题名} · {深色/浅色} · 字号 N%[ · 场景名]`（如 `晴空蓝 · 浅色 · 字号 100%`） | `AppearanceHomeSettingsPage` |
| `profile_v18_privacy_row` | 家庭共享与隐私 | `厨房显示/隐藏 · 家庭共享开关与历史收回`（随 `KitchenFeatureFlag` 实时变化） | `PrivacySharingSettingsPage` |
| `profile_v18_ai_row` | AI 助手与记忆 | `AI 人设、记忆与个人 Key`（管理员追加 `· 管理员路由`） | `AiAssistantSettingsPage` |
| `profile_v18_reminder_row` | 提醒与自动记账 | `通知与权限 · 支付监听 · 分类规则` | `ReminderAutorecordSettingsPage` |

**区块 3 — 「系统与数据」**（`SettingsSectionLabel('系统与数据')` + `SettingsCard(key: 'profile_v18_system_section')`，3 个 `SettingsRow`）

| key | 标题 | 动态摘要 | 进入 |
|---|---|---|---|
| `profile_v18_backup_row` | 数据备份与导出 | `导出 JSON / 账单 CSV · 云端快照` | `BackupExportPage` |
| `profile_v18_connection_row` | 服务器连接与切换 | 未连接 → `未连接 · 配置服务器地址与 API Key`；已连接 → `已连接 {host}[:port]` | `ConnectionAndAccountPage` |
| `profile_v18_diagnostics_row` | 版本与同步诊断 | `v{版本} · {未连接/同步中…/N 项待重试/N 项待同步/已同步/等待首次同步}` | `VersionSyncDiagnosticsPage` |

一级页已不再出现：任何 `TextField`、`ListTile`、业务工具入口、成员 / 邀请 / 秘钥表单、共享 / 厨房 / 主题 / 字号控件。

## 4. 二级页结构

### 4.1 `ConnectionAndAccountPage` —「账号与家庭成员管理」（名片卡 / `profile_v18_connection_row`）
- **账号与连接**（`profile_v18_connection_card`）：当前账号（昵称 / 角色 / `state.currentMember['username']`）摘要；`切换账号` 按钮（**仅 `state.isConfigured` 时显示**，`OutlinedButton`，原 `_switchAccount` 确认逻辑原样迁入：断开并清空本机 `serverUrl / apiKey / currentMember` 后 `Navigator.pop`）；`立即同步`（`state.syncNow(force: true)`）；`重算目标 / 提醒`（`state.reload()`）。
- **服务器接入配置**（`profile_v18_server_config`）：`Server Base URL`（`profile_server_url_field`，`TextEditingController(text: state.serverUrl)`，keyboard url，autocorrect off）；`个人 X-API-Key`（`profile_api_key_field`，可切换显隐，obscured）；**从剪贴板导入邀请码**按钮与 `导入邀请码（粘贴整段口令或邀请码）`（`_importInviteFromClipboard` / `_applyInvite`）；`保存并测试连接`（`_saveAndTest`：登录 → 保存 → 配置 → 保留已有 `memberSettings` / 拉取同步；显示 SnackBar 并 `state.reload()`）；状态消息（`_statusMsg`，显示在表单下方）。
- **管理员 · 成员与密钥分管**（`profile_v18_members_card`，`state.isAdmin` 时显示）：成员数摘要 + 刷新按钮；`_addMember` 表单（昵称、用户名、密码、角色 dropdown：成员/儿童/长辈）；成员列表（`profile_member_row_<name>`：昵称、`R.roleName`、username 与 `id` 前 8 位、`有效`/`已吊销` 状态）；每个成员三项操作：`重置密钥`（`_showKeySheet`：调用 `state.client.resetMemberKey(id)`，弹层展示新密钥、复制、关闭）、`暂停` / `恢复`（`_toggleMemberActive`）、`吊销`（`_revokeMember`，确认弹窗）；`查看我的邀请码`（`_showInviteSheet`：展示我的 `username` 与 `id`，可复制）。成员加载状态、空列表提示、错误均 SnackBar。

### 4.2 `AppearanceHomeSettingsPage` —「外观与首页」（`profile_v18_appearance_row`）
顺序：**首页与共享偏好**卡片（`profile_v17_home_card`）→ `profile_home_prefs_entry`（首页与共享偏好 → `HomePreferencesPage`）→ `profile_week_view_entry`（本周视图 → `WeekViewPage` / 无参回退构造，沿用原有 registry 逻辑）→ **主题配色与场景模式**区：
- 主题色：`blue 晴空蓝 / indigo 暮光紫 / amber 琥珀橙 / rose 玫瑰红 / slate 石墨灰`（原 `_ThemeColorCard` 整卡迁移；点击 `state.setThemeKey(key)`，SnackBar `主题色：{label}`）；
- 深色模式 `SwitchListTile`：`state.setDarkMode(v)`，SnackBar `外观：{深色/浅色}模式`；
- 字号：`ChoiceChip` `小号 0.88 / 标准 1.0 / 大号 1.15 / 特大 1.3`（原 `_FontScaleSection`：`state.setFontScale(scale, label: label)`，SnackBar `字号已切换：{label}`；`ensureVisible` 可滚动）；
- 场景模式：`ChoiceChip` `学生 / 工作 / 长辈大字 / 轮班 / 家庭 / 个人 / 标准`（原 `_SceneModeSection`：`state.applyScene(mode)`，SnackBar `已切换：{label}`）；
- 作息与屏幕监测 `SwitchListTile`：`state.setWellbeingAutoBalanceEnabled(v)`，SnackBar；副标题沿用原文案；
- `恢复标准` 按钮（`TextButton`）：`state.resetAppearance()`，SnackBar `已恢复标准外观`；
- 其余原 `_ThemeColorCard` / `_FontScaleSection` / `_SceneModeSection` 中的说明文案原样保留。

### 4.3 `PrivacySharingSettingsPage` —「家庭共享与隐私」（`profile_v18_privacy_row`）
- **厨房显示**卡片：`显示厨房` `SwitchListTile(key: profile_kitchen_feature_switch)`，标题「显示厨房」、副标题「关闭后隐藏厨房入口，数据与库存不会被删除，可随时重新开启」；逻辑同原 `_toggleKitchenFeature`：`await _kitchenFlag.setEnabled(v)` 成功 → SnackBar `已隐藏厨房入口，厨房数据与库存不会被删除` / `已重新显示厨房入口`，失败 → SnackBar `设置保存失败，已恢复默认显示厨房`；`_kitchenFlag.ensureLoaded()` 与原监听保留。
- **家庭共享与历史收回**区：`profile_family_sharing_entry`（标题「家庭共享」，副标题「三类共享开关、历史分享管理与按年收回」，原 `_SectionCard` 说明改为副标题；点击 → `FamilySharingPage(state: state)`；三类共享开关、历史分享管理与收回、家庭共享账单均在 `FamilySharingPage` 内，原样复用）。
- **隐私与敏感资料**区：`profile_sensitive_docs_entry`（标题「证件与敏感资料保险箱」）→ `SensitiveDocsPage(api: SensitiveDocsService(baseUrl: state.serverUrl, apiKey: state.apiKey))`。**此入口原先只存在于旧 `ProfilePage`，全局「全部功能」目录没有它；瘦身时若不保留会丢失功能，故补在此处。**

### 4.4 `AiAssistantSettingsPage` —「AI 助手与记忆」（`profile_v18_ai_row`）
- `profile_ai_settings_entry`（「AI 助手设置」→ `AiSettingsPage(client: state.client)`；个人大模型 API Key、服务端共享 Key 状态、当前生效配置）；
- `profile_persona_entry`（「AI 人设与记忆」→ `PersonaSettingsPage(client: state.client)`；人设、显式记忆与边界）；
- 仅 `state.isAdmin` 时显示 `profile_v18_llm_admin`（「LLM 路由与管理员面板」占位）：若构造时传入 `onOpenLlmAdmin` 则调用之；否则 SnackBar `管理员 LLM 路由面板即将开放，可先在「AI 助手设置」中配置个人 Key`。**不 import 不存在的 `llm_admin_page.dart`**。

### 4.5 `ReminderAutorecordSettingsPage` —「提醒与自动记账」（`profile_v18_reminder_row`）
- 顶部 `AutoRecordHealthBanner()`（与原页一致的自动记账健康提醒）；
- 卡片头「安卓原生自动采集」+ 刷新权限按钮（`_refreshPermissions` → `NativeBridge.hasUsagePermission` / `hasNotificationPermission`）；
- `profile_auto_record_health_entry`（自动记账健康 → `AutoRecordGuidePage`，返回后刷新权限）；
- `profile_payment_inbox_entry`（支付事件收件箱 → `PaymentInboxPage`：红包待补金额、退款、转账与内部划转留痕）；
- `profile_txn_rules_entry`（记账分类规则 → `TxnRulesPage`：关键词归类、预览后应用）；
- `profile_reminder_schedule_entry`（「日常提醒与静默时段」：原 `_configureReminders` 对话框整段迁入——提醒类型 checkbox、起止整点下拉；`state.saveReminders(enabled, quiet)`；未连接成员时禁用）；
- 两个权限行（原整卡）：屏幕时长采集（使用情况访问）→ `NativeBridge.openUsageSettings()`；微信 / 支付宝通知记账（本地解析）→ `NativeBridge.openNotificationSettings()`；显示授权状态并刷新；底部说明与 `权限状态：通知使用权… · 使用情况访问…` 文本。

### 4.6 `BackupExportPage` —「数据备份与导出」（`profile_v18_backup_row`）
- `profile_v18_export_json`（「导出全量 JSON」：`state.client.exportData()` → 复制到剪贴板，显示大小 / 条数 SnackBar `已复制到剪贴板（N 条记录，约 K KB）`，失败给出 SnackBar；仅 `state.isConfigured` 可用，否则提示先连接服务器）；
- `profile_v18_export_csv`（「导出账单 CSV」：`state.exportLedgerCsv()` → 「导出并复制」/提示；无交易时 SnackBar 告知）；
- `profile_v18_cloud_snapshot`（「立即云端快照」：`state.triggerCloudBackup()` → SnackBar `已触发云端快照，可在服务端查看` 或失败消息；`isConfigured` 才可用）；
- 云端快照说明文案（原页原文）。

### 4.7 `VersionSyncDiagnosticsPage` —「版本与同步诊断」（`profile_v18_diagnostics_row`）
- **版本**卡片：`profile_v18_version_tile`（当前版本，`normalizeVersion(kAppVersion)`）；`profile_v18_check_update` 按钮（`state.checkUpdate()`，显示检查结果 / 更新提示 / 下载跳转 SnackBar，逻辑同原 `_checkUpdate`）；
- **同步状态**卡片：实时读取 `state.isSyncing / pendingOutboxCount / failedOutboxCount / lastSyncTime / isConfigured`；`立即同步`（`state.syncNow(force: true)`）与 `重算目标 / 提醒`（`state.reload()`）；最近同步时间。

## 5. 原入口 → 现路径对照表

### 5.1 旧 `ValueKey` / 文案 → 新落点

| 旧 key / 文案 | 新落点 | 状态 |
|---|---|---|
| `profile_v17_home_card` | 「外观与首页」二级页顶部卡片 | 保留 |
| `profile_home_prefs_entry`（首页与共享偏好） | 「外观与首页」→ 复用 `HomePreferencesPage` | 保留 |
| `profile_week_view_entry`（本周视图） | 「外观与首页」→ 复用 `WeekViewPage` | 保留 |
| `profile_family_sharing_entry`（家庭共享） | 「家庭共享与隐私」→ 复用 `FamilySharingPage` | 保留 |
| `profile_kitchen_feature_switch`（显示厨房 / 副标题原文） | 「家庭共享与隐私」→ `SwitchListTile` | 保留 |
| `profile_persona_entry`（AI 人设与记忆） | 「AI 助手与记忆」→ `PersonaSettingsPage` | 保留 |
| `profile_ai_settings_entry`（AI 助手设置） | 「AI 助手与记忆」→ `AiSettingsPage` | 保留 |
| `profile_auto_record_health_entry`（自动记账健康） | 「提醒与自动记账」→ `AutoRecordGuidePage` | 保留 |
| `profile_payment_inbox_entry`（支付事件收件箱） | 「提醒与自动记账」→ `PaymentInboxPage` | 保留 |
| `profile_txn_rules_entry`（记账分类规则） | 「提醒与自动记账」→ `TxnRulesPage` | 保留 |
| `profile_sensitive_docs_entry`（证件保险箱） | 「家庭共享与隐私」› 隐私与敏感资料 › 证件与敏感资料保险箱 → `SensitiveDocsPage` | 保留（二级页） |
| `profile_anniversary_entry`（纪念日） | 移出一级页：首页「全部功能」› 纪念日（`home_sheets.dart` L440）与首页 spotlight 承载 | 有意移除（业务工具） |
| 连接表单（旧页无 ValueKey；文案 `Server Base URL` / `个人 X-API-Key` / 粘贴邀请码 / 保存并测试连接 / 切换账号） | 「账号与家庭成员管理」；新增 key：`profile_v18_connection_card`、`profile_v18_server_url_field`、`profile_v18_api_key_field`、`profile_v18_paste_invite`、`profile_v18_save_and_test`、`profile_v18_switch_account` | 迁入二级页并补 key |
| 成员管理（旧页无 ValueKey；文案 `分配新成员` / `重置密钥` / `暂停` / `恢复` / `吊销` / `查看我的邀请码`） | 「账号与家庭成员管理」› 管理员 · 成员与密钥分管；新增 key：`profile_v18_members_card`、`profile_v18_add_member_button` | 迁入二级页并补 key |
| `profile_v18_account_card` / `profile_v18_sync_status` | 一级页名片卡 | 新增 |
| `profile_v18_appearance_row` / `profile_v18_privacy_row` / `profile_v18_ai_row` / `profile_v18_reminder_row` | 一级页核心 4 行 | 新增 |
| `profile_v18_backup_row` / `profile_v18_connection_row` / `profile_v18_diagnostics_row` | 一级页系统 3 行 | 新增 |
| `profile_v18_llm_admin` | 「AI 助手与记忆」› 管理员区占位入口（仅 `isAdmin`） | 新增（第二波 ai-app 接线） |
| `profile_v18_dark_mode_switch` / `profile_v18_theme_<key>` / `profile_v18_font_<scale>` / `profile_v18_scene_<mode>` / `profile_v18_metrics_switch` | 「外观与首页」 | 新增（旧页这些控件无 key） |
| `profile_v18_export_json` / `profile_v18_export_csv` / `profile_v18_cloud_snapshot` | 「数据备份与导出」 | 新增 |
| `profile_v18_version_tile` / `profile_v18_check_update` / `profile_v18_sync_headline` / `profile_v18_sync_now` / `profile_v18_recalc_rules` | 「版本与同步诊断」 | 新增 |
| `profile_v17_tools_card` / `profile_v17_tool_homework|shift|handoffs|reconcile|fixed_costs` | 移出一级页（全局侧栏 + 首页「全部功能」承载）；旧 key 不再保留 | 有意移除 |
| `profile_health_entry` / AI 个人周报 / 趋势与预算 / AI 简报 / 资产折旧 / 情绪等业务入口 | 移出一级页（全局侧栏 + 首页「全部功能」承载） | 有意移除 |

### 5.2 原功能 → 新路径（不丢功能）

| 原 ProfilePage 功能（v1.7） | 新路径 |
|---|---|
| 成员头像 / 昵称 / 在线同步状态 | 一级「我的」› 名片卡（`profile_v18_account_card`） |
| 立即同步 / 重算目标提醒（顶部按钮） | 名片卡 →「账号与家庭成员管理」；或 一级「版本与同步诊断」 |
| Server Base URL / 个人 X-API-Key / 粘贴邀请码 / 保存并测试连接 | 一级「服务器连接与切换」或 名片卡 →「账号与家庭成员管理」› 服务器接入配置 |
| 切换账号（已连接时） | 名片卡 /「账号与家庭成员管理」› 账号与连接 › `切换账号` |
| 管理员 · 成员与密钥分管（新增成员、成员列表、重置密钥、暂停/恢复、吊销、我的邀请码） | 名片卡 /「服务器连接与切换」→「账号与家庭成员管理」› 管理员区（仅管理员可见） |
| 主题色 5 选 1 / 深色模式 / 字号 4 档 / 场景模式 7 选 1 / 作息监测 / 恢复标准 | 一级「外观与首页」› 主题配色与场景模式 |
| 首页与共享偏好、本周视图 | 一级「外观与首页」› 顶部卡片 |
| 家庭共享（三类共享开关、历史分享管理、按年收回、共享账单） | 一级「家庭共享与隐私」› 家庭共享 → `FamilySharingPage` |
| 显示厨房开关 | 一级「家庭共享与隐私」› 厨房显示 |
| 证件 / 保单敏感资料保险箱（`profile_sensitive_docs_entry`） | 一级「家庭共享与隐私」› 隐私与敏感资料 › 证件与敏感资料保险箱 |
| 纪念日（`profile_anniversary_entry`，原自动记账卡内） | 移出「我的」一级页：首页「全部功能」› 纪念日；首页 spotlight 同样可达（`home_v16_spotlight.dart`） |
| AI 助手设置（个人 Key / 模型 / 服务端共享 Key 状态） | 一级「AI 助手与记忆」› AI 助手设置 → `AiSettingsPage` |
| AI 人设与记忆 | 一级「AI 助手与记忆」› AI 人设与记忆 → `PersonaSettingsPage` |
| 管理员 LLM 路由（新增占位） | 一级「AI 助手与记忆」› 管理员 › LLM 路由与管理员面板（`profile_v18_llm_admin`；`onOpenLlmAdmin` 或 SnackBar） |
| 通知使用权 / 使用情况访问权限状态与去设置 | 一级「提醒与自动记账」› 安卓原生自动采集 |
| 支付监听引导 / 自动记账健康（通知使用权、电池优化、自启动、最近捕获） | 一级「提醒与自动记账」› 自动记账健康 → `AutoRecordGuidePage` |
| 支付事件收件箱 / 记账分类规则 | 一级「提醒与自动记账」› 对应入口 |
| 日常提醒与静默时段 | 一级「提醒与自动记账」› 日常提醒与静默时段（弹窗逻辑原样） |
| 导出全量 JSON / 导出账单 CSV / 立即云端快照 | 一级「数据备份与导出」 |
| 检查更新 / 当前版本 | 一级「版本与同步诊断」› 版本 |
| 同步状态诊断（同步中 / 待同步 / 失败 / 最近同步） | 一级「版本与同步诊断」› 同步状态（名片卡状态行亦实时显示） |
| 业务工具：AI 个人周报、趋势与预算、健康数据、纪念日、家务、作业助手、排班、任务交接、对账、固定支出、资产折旧、今日简报、厨房、相册、足迹、模块开关等 | 移出「我的」一级页；由**全局侧栏**与**首页「全部功能」**承载（`app/lib/widgets/home/home_sheets.dart` 目录已核对包含：纪念日 L440、趋势与预算 L771、家庭厨房 L831、家庭相册 L844、作业助手 L883、排班 L891、任务交接 L895、对账 L901、固定支出 L909、足迹地图 L723、健康趋势 L428、资产折旧 L464、今日简报 L747、自动记账健康 L422 等） |

## 6. 测试

### 6.1 新测试 `app/test/profile_v18_test.dart`（13 个用例，全绿）

1. `一级页仅 3 个区块…`：`Card` 恰 3 个、7 个 `SettingsRow`、名片卡 + 7 个入口行 key；无非 `SettingsRow` 的 `ListTile`、无 `TextField`、无任何旧业务/设置控件文案。
2. `名片卡显示昵称、家庭角色与在线同步状态；点击进入账号与家庭成员管理`：昵称 / 角色 / 状态行；点卡片 → 标题「账号与家庭成员管理」、URL 输入框（预填 `state.serverUrl`）、API Key 输入框、`profile_v18_members_card`。
3. `已连接时名片卡状态与连接摘要更新`。
4. `外观与首页：主题色、深浅模式、字号、场景即时生效并写入本地偏好`：进入后验证首页偏好 / 本周视图入口与主题区全部控件，点主题色 / 深色 / 大号 / 长辈大字模式 / 恢复标准并断言 `state` 与 `SharedPreferences`；返回一级页摘要随之更新（`… · 字号 122%`）。
5. `家庭共享与隐私：厨房开关、共享开关、历史分享入口与敏感资料保险箱可达`：`profile_kitchen_feature_switch` 切换并断言 `flag.enabled` / 持久化 / SnackBar / 一级摘要变化；点 `profile_family_sharing_entry` 验证进入 `FamilySharingPage` 后返回；`profile_sensitive_docs_entry` 进入 `SensitiveDocsPage`（标题「证件与保单」）后两级返回一级页。
6. `AI 助手与记忆：人设入口保留；管理员可见 LLM 路由占位；非管理员不显示`：`profile_persona_entry`、`profile_ai_settings_entry` 存在；`isAdmin` 时 `profile_v18_llm_admin` 存在，点击触发传入的 `onOpenLlmAdmin` 回调（不 import 不存在页面）；非管理员不显示该入口。
7. `提醒与自动记账：通知权限、支付监听引导、分类规则、日常提醒入口齐全`：`AutoRecordHealthBanner` 区域入口、`profile_payment_inbox_entry`、`profile_txn_rules_entry`、`profile_reminder_schedule_entry`、使用情况访问 / 通知使用权两行、副标题「自动记账健康」「支付事件收件箱」「记账分类规则」等。
8. `数据备份与导出：导出 JSON / CSV 与云端快照入口可用`：进入页面见三入口；未连接时相应用例给出提示 / 禁用态；返回。
9. `版本与同步诊断：显示版本、同步状态与检查更新 / 立即同步 / 重算入口`。
10. `服务器连接与切换：同一二级页可完成账号与成员管理`（`profile_v18_connection_row` → 与名片卡相同的 `ConnectionAndAccountPage`）。
11. `360x640 单屏可看完`：`scrollable.position.maxScrollExtent == 0`，最后一行底部 ≤ 640，无溢出。
12. `320 宽窄屏无溢出` + 13. `360 宽窄屏无溢出`：遍历进入 7 个二级页 + 外观 / 隐私页内滚动到底，`tester.takeException()` 为 null。

### 6.2 运行结果

- `flutter analyze --no-pub lib/pages/profile_page.dart lib/pages/settings test/profile_v18_test.dart test/profile_v17_test.dart test/decor_actions_test.dart test/kitchen_feature_flag_test.dart test/ai_assistant_test.dart` → **14 issues，全部为 `info - deprecated_member_use`（`package:flutter/material.dart` 被 Flutter 3.47+ 标记 deprecated，全仓所有页面文件均如此，非本次引入）；0 error、0 warning**。
- `flutter test --no-pub test/profile_v18_test.dart test/profile_v17_test.dart test/sharing_v17_test.dart test/decor_actions_test.dart test/kitchen_feature_flag_test.dart test/ai_assistant_test.dart` → **+87: All tests passed!**（profile_v18 13、profile_v17 5、sharing_v17 16、decor_actions 若干、kitchen_feature_flag 若干、ai_assistant 若干，全部通过）。
- 关联测试 `app_drawer_v18_test.dart`、`home_v16_spotlight_test.dart`、`week_view_test.dart` 通过。
- **与本次无关的既有失败（需 lead 知悉）**：`app/test/home_compact_test.dart` 当前有 6 个用例失败，报 `Found 2 widgets with key [<'home_card_quick'>]` 与 `Found 0 widgets with text "记作业"`，源于并行代理对 `home_view.dart / home_sheets.dart` 的改动；`profile-slim` 从未修改任何 home 相关文件。

## 7. 交接与注意事项

1. **`onOpenLlmAdmin` 接线点**：`ProfilePage({required state, kitchenFlag, onOpenLlmAdmin})` 已预留可选 `VoidCallback? onOpenLlmAdmin`，透传给 `AiAssistantSettingsPage`。第二波 `ai-app` 创建 `app/lib/pages/llm_admin_page.dart` 后，只需在构造 `ProfilePage` 时传入 `onOpenLlmAdmin: () => Navigator.push(... LlmAdminPage ...)`（或让 `AiAssistantSettingsPage` 直接 import 新页）；当前未接线时点击 `profile_v18_llm_admin` 只显示 SnackBar，不 import 不存在文件。`ProfilePage` 现有调用方（`home_view` / `main.dart` 等）不传该参数也能正常编译。
2. **`SensitiveDocsService` 构造**：二级页每次点击用 `SensitiveDocsService(baseUrl: state.serverUrl, apiKey: state.apiKey)` 构造（与旧页一致复用 AppState 的地址与密钥）；若日后 `NetworkScope` / 测试需要注入 http client，可在此处接入。
3. **`AppStateRegistry.current = state`**：原页在 `initState` 登记，新页在 `build` 中登记，保证无参 `HomePreferencesPage` / `WeekViewPage` 回退仍有效（`profile_v17_test` 已覆盖）。
4. **`SettingsScaffold` 的 `AlwaysScrollableScrollPhysics`**：便于窄屏与「首页偏好」等子页滚动一致；一级页 `ListView` 内容在 360×640 下不滚动（测试断言 `maxScrollExtent == 0`）。
5. **未改动**：`main.dart`、`tokens.dart`、`app_state.dart`、`api_client.dart`、`home_view.dart`、`ai_chat_page.dart`、`travel_page.dart`、`chat widgets`、`pubspec.yaml`、`docs/v18/patch-requests/`（无需）。
6. **未 commit**：按约定所有改动留在工作区。
