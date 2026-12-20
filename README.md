# LifeOS（生活数字看板）

面向**本人与家人（≤6 人）**的生活操作系统：Android 客户端 + 私有云服务器后端。

当前版本 **1.5.2+13**（Android 客户端与服务端同时升级到 1.5.2，主题「分享扩展热启动修复」）。发布包与验收说明见 [release/1.5.2/部署与验收.md](release/1.5.2/部署与验收.md)；**APK 1.5.2+13 已推送并安装到真机**（`versionCode=13`，冷/热启动系统分享均已实测通过：提示「已存入收集箱」并进入收集箱）；1.5.2 服务端离线包已备好，本轮未操作线上服务器（2026-12-20 17:15 后线上 47.109.198.146:3000 不可达：PC 端口可连但 HTTP 空回复、手机侧超时，需你检查），需你执行两条命令。上一版见 [1.5.1](release/1.5.1/部署与验收.md)、更早见 [1.4.9](release/1.4.9/部署与验收.md)、更早见 [1.4.8](release/1.4.8/部署与验收.md)、[1.4.7](release/1.4.7/部署与验收.md)、[1.4.6](release/1.4.6/部署与验收.md)、[1.4.5](release/1.4.5/部署与验收.md)、[1.4.4](release/1.4.4/部署与验收.md)、[1.4.3](release/1.4.3/部署与验收.md)、[1.4.2](release/1.4.2/部署与验收.md)、[1.4.1](release/1.4.1/部署与验收.md)。

**1.5.2 主题「分享扩展热启动修复」**：修复 1.5.1 中 App 已在运行时从系统分享文字/链接进来不被消费（singleTop → onNewIntent，Dart 侧不再读取原生文本）的问题——新增 app/lib/services/shared_text_inbox_watcher.dart（SharedTextInboxWatcher 在回到前台 resumed 时消费原生分享文本，防重入、异常不阻断；showSharedSavedHintAfterFrame 在帧结束后弹 SnackBar「已存入收集箱」，冷启动 Scaffold 未挂载也能显示），main.dart 在 initState attach、保留 init 完成后消费一次的冷启动路径、dispose detach，share_inbox_test.dart 6 项；冷/热启动真机均验证通过。服务端仅版本号与 /api/app/version changelog 变为 1.5.2，无接口/数据库/环境变量变化，与 1.5.1 功能等价。

**1.5.1 主题「数据可靠性 + 界面重构 + 记账与家庭协作增强」**：① 数据可靠性：增量同步游标（`after_seq` → `next_cursor/has_more/next_seq`，客户端 `sync_cursor_v1` 整批成功后才落盘，服务端缺游标自动全量重置）、离线写队列 `outbox.dart`（4xx 明确失败不重试、409 保留冲突）、单资源容错与字段级缓存、回收站（`GET /api/recycle`、`POST /api/<resource>/:id/restore`，404/409 语义）、备份成对产出 `.db + -uploads.tar.gz`、恢复脚本 `dist/restore.js`（`--dry-run/--force/--skip-uploads`）、`deploy/versions.py --check/--set`。② 界面：`theme/tokens.dart` 与 `widgets/common/` 通用组件（`AppCard/AppSectionTitle/AppEmptyState/AppSummaryStrip/AppAsyncView`），首页信息层级与空态、摘要条、全部功能面板加搜索/最近使用/分组图标、家庭页改为家庭协作卡 + 足迹卡 + 留言板/订阅/证件三页签、足迹页重做（记录列表/统计条/只读地图卡/年度时间线/全屏编辑，删除地图选点与选择省份）。③ 记账与家庭协作：周期账 `recurring_rules`（每日 00:10 Asia/Shanghai 自动生成，幂等 `recurring:<ruleId>:<yyyyMMdd>`，`POST /api/recurring/run` 可手动补当天）、CSV 导入 `POST /api/transactions/import`（≤2000 行/批，`{imported, skipped, errors[]}`，Android 原生文件选择器）、疑似重复合并（同成员/方向/金额/±5 分钟）、AA 结算（`transactions.split_json`）、家庭相册 `family_photos` + `POST /api/uploads/photo`（≤5MB jpg/png/webp）、专注计时 `focus_sessions` + `focus_page.dart`（时间戳计时/本地通知/最近 10 条）、ICS 日历订阅 `GET /api/export/ics?token=<apiKey>` 与 Web 看板 `GET /dashboard?token=<apiKey>`（仅此两处接受 `?token=`）+ 日历订阅页。数据库变更自动幂等：新增 `recurring_rules`（私人）/`family_photos`（共享）/`focus_sessions`（私人）三表，`transactions` 安全重建（`source` 放宽为 `manual/auto_notification/recurring/import`、新增 `split_json`）；`compose.patch.yml` 新增 `./backups:/data/backups` 挂载；无新增环境变量。生活上下文 AI 数据域扩到 21 个（新增 `recurring` / `focus`）。

**1.4.9 新增「家庭厨房」**：全部功能 →「家庭」分组 →「家庭厨房」，三个页签「库存 / 菜谱 / 餐单」。库存记录食材（数量 / 分类 / 到期日 / 存放位置 / 备注），按已过期、3 天内临期、其他分组并汇总数量；「识图入库」用 AI 视觉模型从照片识别多行食材（最多 30 条，空名丢弃、日期校验可空、超限截断并提示），结果可逐条修改后批量入库。菜谱支持配料（名称 + 数量）、步骤、分类、备注与收藏；「看缺什么」按本地规则（精确 / 食材别名多跳归一且防环 / 包含）+ 可选 AI 归一，与库存比对列出缺料，可勾选「把缺料加入购物清单」（与未完成购物项按别名去重，记录 `source_recipe_id`）；未配 LLM 时缺料分析仍可用。餐单顶部一周日期条，按天安排早餐 / 午餐 / 晚餐，可关联菜谱。AI 助手新增 `propose_pantry_item` / `propose_recipe` 两个工具（共 6 个）与 `pantry` / `recipe` 动作块（支持提交与撤销），生活上下文新增 `pantry` / `recipes` / `meals` 三域（共 19 域），`/api/ai/plan` 的 meal 场景白名单扩展为 shopping / pantry / recipe。服务端新增 `server/src/lib/kitchen.ts`、`routes/kitchen.ts`；数据库新增 4 张共享表（`pantry_items`、`recipes`、`meal_plans`、`ingredient_aliases`，进入同步与 change_seq）与 `shopping_items` 两列（`source_recipe_id`、`from_pantry`，老库启动自动幂等补列）。

客户端保留「今日 / 行动记账 / 家庭 / 我的」四个入口。首页（一屏紧凑版，本轮未改结构）是第一屏操作中心，从上到下 9 层：问候（左侧 ☰ 菜单按钮打开侧边栏、右侧刷新，状态栏下留白 10dp）与地区 → **实时天气卡**（支持手机定位：Open-Meteo 直连，失败回退简报天气快照）→ **油价折叠行**（默认一行摘要，点开完整卡；地区按省/市/区正确解析，四川显示 `92号 8.11 · 95号 8.67 · 0号 7.73`，不再回退北京价）→ **今日重点**（只来自用户置顶的未完成待办；学生模式标题旁小胶囊显示当前/下一节或「今日无课」，不再有独立「接下来」大卡）→ 快捷四宫格「记一笔 / 添重点 / 课表 / 全部功能」→ **今日 AI 简报**入口 → **AI 助手紧凑输入行**（点示例胶囊直接发问）→ 家庭与个人摘要一行四项 → 全部功能行（面板按四组陈列）。手机定位会经服务端双源逆地理成省/市/区，连同 `weather_province`/`weather_district` 一起写回 `member_settings`，天气、简报、油价与 AI 对话的地区保持一致；简报地区与本机不一致会自动按当前地区重新生成一次。快递、心愿、购物、用药、证件/保单、家庭日程、考试、成绩单 8 类新增表单顶部有「AI 识图」：拍照/选图后自动回填、**不自动保存不关窗**，核对后手动保存。其余：课程与考试、收集箱、预算与账本、心愿、快递、家庭购物与轮值、分时用药、周报与月度洞察及 AI 对话（Context Gateway 分领域读后台数据、默认开启个人数据感知、「已参考」来源胶囊、最多 3 张图片看图问答、LaTeX 公式渲染、提案回执与撤销；**1.4.6 起联网搜索只是增强，搜不到/超时也会调用大模型，基于自身知识回答并标注「未联网核实」，编造的引用编号会被清除**）。「家庭 → 留言板」改为乐观发送（点击即上屏、只写单条消息并局部刷新，失败回滚并回填输入框），时间统一按手机本地时区显示（今天 HH:mm / 昨天 / 今年 MM-dd HH:mm / 跨年）。「家庭 → 足迹」按真实足迹产品重做：进度卡 + 新矢量地图（双指缩放/拖拽/双击/放大按钮/适配已点亮城市/缩放倍率），≥1.55× 显示点亮城市渐变点与标签、点城市弹出行程照片聚合卡；内置 34 省 417 地级市离线坐标；「点亮新足迹」支持搜索全球城市/景点/区县（`/api/places/search`，失败回退本地 417 城）、使用当前定位自动补齐省市区、地图选点、选择省份、出发/返程日期、备注、**旅行照片 0/6**（相册/拍照压缩 1080px 上传后绑定行程，在城市弹层联动展示，可全屏），城市代表图按 维基 → 必应图片 → 百度百科 获取并标注来源、失败占位。其他：「我的」场景模式 5 项与字号四档（小号/标准/大号/特大）真实生效并持久化，「检查更新」真调 `/api/app/version`，「切换账号」清本机 Key/缓存/提醒，吊销成员有二次确认；「趋势」页重写为「趋势与预算」（预算总览、分类进度、单项调整、设置预算），不再空白。到「我的 → 日常提醒与静默时段」选择本机提醒。**1.4.7 起 AI 助手全面增强**：每位成员可保存自己的大模型 API Key（服务端默认 Key 兜底，AES-256-GCM 加密、只显示尾号掩码，可测试连接与清除）；一条回复可给多个待确认操作提案（最多 8 个）并「全部确认（N）」批量提交/逐条撤销，新增「加入家庭购物清单」提案；支持 function calling 工具调用（模型不支持自动回退文本动作块）；新增 AI 规划入口「这周怎么安排 / 这个月为什么超支 / 今晚吃什么」（`POST /api/ai/plan`，按周/预算/晚餐场景读生活数据，只允许对应类型的待确认提案）；AI 数据域扩到 16 个（新增证件保单、留言板）；配额按功能组计量并可按组设 token 限额。**油价地区修复、AI 回答、地点搜索、代表图等服务端能力需把服务端升级到 1.4.6；1.4.7 的 AI 助手新功能需升级到 1.4.7；只装 APK 时旧功能与降级逻辑可先体验。** **1.4.8 修复每日简报「AI刷新」HTTP 400**：定位只拿到坐标（逆地理失败、city/province 为空）时，客户端 `buildBriefingGenerateBody` 不再发送空白地区字段；服务端 `POST /api/briefings/generate` 的 city/province/district 接受空串/null 并回退到成员设置（`member_settings.weather_*`）；`rollback.sh` 增加旧覆盖层目录已被清理时的保护逻辑（自动移除失效覆盖层、回退内置镜像）。**

## 当前状态（1.5.2）

| 模块 | 状态 |
| :--- | :--- |
| 后端 Fastify + SQLite(WAL)：鉴权、资源路由、同步、备份、导出 | ✅ 单人及家庭隔离、越权拒绝、软删、备份通过 99 项验证 |
| 版本化同步与导出 | ✅ `change_seq` 单调游标（`after_seq`/`next_cursor`/`next_seq`）、旧 `since`/`offset` 协议兼容、导出 keyset、`GET /api/recycle` 与 `POST /api/:resource/:id/restore`；**78 项专项验证** |
| 账期 / 周报 / 月度洞察 / 规则 | ✅ 北京时间半开区间、`completed_at` 归属、代码算数模型只解读；27 项专项验证 |
| 简报（天气 / 油价 / 资讯 / AI 羊毛） | ✅ 双天气源降级与时效标注、新闻规范 URL 与事件去重、油价单位价种校验；**1.4.6 油价按地区解析**：`lib/region-data.ts` 离线行政区划索引 + `lib/region.ts`（省/市/区/简称/自治州归一），`fetchOilPrice` 用正确省级页并按 GBK/UTF-8 解码，解析失败明确报错**不回退北京/全国**；`daily_briefings` 写三地区字段并透传 `region_used`，App 地区不一致自动重生成一次；**18 项专项验证** |
| AI 数据感知（Context Gateway） | ✅ `lib/ai-data.ts`：**21 个领域**词典意图识别（含追问继承、开放问题全景六域；1.4.7 新增 `certificates` 证件保单、`messages` 留言板，1.4.9 新增 `pantry`/`recipes`/`meals`，1.5.1 新增 `recurring` 周期账与 `focus` 专注）、按 `owner_id` 隔离取数、1300 字预算装箱与截断标注、历史 16 条/5000 字上限；`data_domains` 经 meta/done/历史回传并显示「已参考」；**73 项专项验证** |
| AI 多模态与公式渲染 | ✅ `images`（≤3 张、每张 ≤2MB、校验 uploads 转 data URL）+ `images_json` 幂等迁移；客户端图片选择/上传/缩略图/全屏预览；纯 Dart LaTeX 渲染（`math_view.dart`）覆盖分式/根号/上下标/矩阵/`\boxed` 等，未知命令降级；51 项公式相关测试 |
| AI 助手与提案证据链 | ✅ 1.4.6 去掉「搜不到不调用模型」硬闸门：联网搜索仅增强，无结果/异常/超时仍调用大模型，自身知识回答标注「未联网核实」，`sanitizeCitationMarkers` 清理编造编号；`web-search.ts` 每引擎 7.5–8s 超时、修复 Bing/360 解析、删搜狗、百度反爬空页自动兜底；引用来源、受限查询、提案独立落库、提交/撤销回执闭环；**31 项专项验证**（1.4.5 为 27）。**1.4.7 AI 助手增强**：每人独立 Key（`member_llm_configs` + `secret-box.ts` AES-256-GCM、`ai-credentials.ts`、`routes/ai-settings.ts`；`GET/PUT/DELETE /api/ai/settings`、`POST /api/ai/settings/test`，只回掩码、回退 server Key、401 映射中文引导）；配额分组 `chat/plan/recognize/…` 与 `AI_FEATURE_TOKEN_LIMITS`（429 超额提示、会话列表 `quota.features`）；多提案（≤8、`:::actions [...]` 数组块、去重、`rejected`）与 `POST /api/actions/batch` 批量提交（1–20 条、逐条结果、幂等 `repeated`、部分失败、逐条撤销）；新增 `shopping` 提案（写入家庭购物清单）；`lib/ai-tools.ts` 4 个 function calling 工具与「不支持工具」自动回退文本动作块；`POST /api/ai/plan` 三场景（`lib/ai-plan.ts`，SSE，`allowedActionTypes` 白名单，`feature='plan'` 独立配额组）；`check-ai.mts` **40 项**、`check-ai-settings.mts` **21 项**、`check-ai-plan.mts` **41 项**、`check-actions-batch.mts` **10 项**专项验证 |
| Flutter 客户端 | ✅ 4-Tab、完整分页、课表节次、待办分组、金额分精度；**483 项测试全部通过**（1.4.9 为 308；1.5.1 新增 `common_widgets_test` 11、`acc_data_151_test` 19、`focus_timer_test` 26、`focus_page_test` 16、`ledger_duplicates_test` 10、`ledger_aa_test` 7、`recurring_test` 13、`calendar_subscribe_test` 8 等），analyze 0 error / 0 warning（101 条既有 info） |
| 1.4.7 AI 助手设置（BYOK） | ✅ 新 `ai_settings_page.dart`（状态卡显示来源：个人 Key / 服务端共享 Key / 未配置、生效模型、Base URL、掩码 Key；API Key `obscureText` 留空保持不变；保存 / 测试连接（显示延迟与模型回复）/ 清除个人配置二次确认 / 加载失败重试）；「我的」页与 AI 对话 AppBar 入口；`api_client.dart` 新增 `getAiSettings / saveAiSettings / clearAiSettings / testAiSettings / commitActionsBatch / streamAiPlan`（`streamAiChat` 签名与行为不变）；未配置提示条「尚未配置大模型 · 去设置」与错误 SnackBar 的「去设置」 |
| 1.4.7 AI 规划与多提案客户端 | ✅ 新会话「这周怎么安排 / 这个月为什么超支 / 今晚吃什么」三入口走 `/api/ai/plan` SSE；多提案按 `proposal_id` 独立回执，同消息 ≥2 条未处理时「全部确认（N）」调 `commitActionsBatch` 并支持批量撤销，shopping 卡「确认加入」；兼容无 `proposal_id` 的旧消息（按同类型出现顺序配对回执） |
| 1.4.6 留言板 | ✅ 乐观发送（立即上屏并清空输入、单条 `PUT /api/resources/messages`、成功后只刷新留言、失败回滚回填）、置顶/删除同样乐观；`formatMessageTime` 服务端 UTC 转本地（今天 HH:mm / 昨天 / 今年 MM-dd / 跨年）；`flutter_localizations` zh_CN 中文化；**27 项相关测试**（time_format 13 + region_sync 9 + family_message 5 中时间/同步部分） |
| 1.4.6 足迹地图重做 | ✅ 新 `travel_map_view.dart`（进度环卡、矢量省界+九段线、双指缩放/拖拽/双击/±/适配已点亮/倍率、≥1.55× 城市渐变点与标签、点城弹聚合卡、320×640 适配）；`china_cities.dart` 34 省 417 地级市离线坐标；新 `trip_editor_sheet.dart`：搜索全球地点（`GET /api/places/search`，Open-Meteo，失败回退本地）、使用当前定位+逆地理补省市区、地图选点、选择省份、相册/拍照多图压缩 1080px 上传并写 `trips.photo_urls_json`（0/6 张）；`GET /api/place-photo`（维基→必应图片→百度百科，标来源，失败占位）；**专项 31 项**（china_cities 7 + place_map 9 + place_services 15） |
| 1.4.6 装饰按钮清理 | ✅ 场景模式 5 项真实持久化并联动字号；字号四档；「检查更新」真调 `/api/app/version` 按版本比较四种结论；吊销成员二次确认；「切换账号」确认后清本机 Key/缓存/提醒；「趋势与预算」页重写（预算总览/分类进度/单项调整/设置预算/无作息说明卡）；**decor_actions 16 项测试** |
| 1.4.5 定位联动与菜单 | ✅ 首页状态栏下留白 10dp、最左 ☰ 打开侧边栏（仍一屏 `maxScrollExtent==0`）；`POST /api/geo/reverse` 双源逆地理（Nominatim → BigDataCloud，24h 缓存），`useCurrentLocation`/地区面板解析后写回 `member_settings.weather_city` 并刷新简报，天气/简报/油价/AI 地区统一；**32 项专项验证** |
| 1.4.5 AI 识图填表 | ✅ `POST /api/recognize-image` 9 类白名单（快递/心愿/购物/用药/证件保单/日程/考试/成绩单 + 1.4.9 `pantry` 厨房识图入库），`meteredCompletion` 计配额、429 透传、原图不落盘、金额日期清洗与敏感串脱敏；客户端 `RecognizeFillButton` 接入 8 处表单（pantry 在家庭厨房页），只回填不自动保存；**42 项专项验证** + 客户端 18 项表单测试 |
| 1.4.4 一屏首页与定位（保留） | ✅ 首页压缩为 9 层一屏（360×800 净高 612dp/视口 650dp，大字体自适应并保滚动兜底）；`ACCESS_FINE/COARSE_LOCATION` + MethodChannel 真实定位，天气卡/地区面板可选用当前定位；APK `1.4.4+5` 已安装并启动手机核对 |
| 1.4.3 足迹地图（保留） | ✅ 真实省界离线足迹地图、城市打点、缩放/全屏、年度时间线、点亮/编辑足迹表单 |
| Android 原生采集 | ✅ 支付通知解析（状态/方向/金额/规则版本/交易号）+ 提醒事件；Kotlin 离线编译通过，待真机实测 |
| 容器化与离线升级包 | ✅ `release/1.4.6/`：`LifeOS-1.4.6.apk`（61,502,862 字节，`1.4.6+7`，SHA-256 `60221a71…657eec`）+ 42 文件离线服务端包（186,354 字节，SHA-256 `59215028…2c5be3`，仅 JS/SQL/部署脚本，无密钥）+ `SHA256SUMS` + `部署与验收.md` + `screenshots/`；`install.sh` 一条命令自动处理 1.4.1–1.4.5 旧 override、备份到 `/data/pre-1.4.6-<ts>.db`、空库冒烟、校验、失败回滚、成功后删归档；**APK 1.4.6 已安装真机并核对**；服务端离线包已备好，**本轮未操作线上服务器** |
| 1.4.7 发布包 | ✅ `release/1.4.7/`：`LifeOS-1.4.7.apk`（61,831,118 字节，`1.4.7+8`，SHA-256 `a288ed71…b14080`）+ 47 文件离线服务端包（206,606 字节，SHA-256 `b9971d77…e88e7d`，仅 JS/SQL/部署脚本，无密钥）+ `SHA256SUMS` + `部署与验收.md` + `screenshots/home_147.png`；`install.sh` 自动处理 1.4.1–1.4.6 旧 override、备份 `/data/pre-1.4.7-<ts>.db`、空库冒烟（要求 1.4.7）、失败回滚、成功后删归档；**APK 1.4.7 已安装真机并冷启动核对首页正常**；服务端离线包已备好，**本轮未操作线上服务器** |

| 1.4.8 每日简报 AI 刷新 400 修复 | ✅ 客户端 `app/lib/services/api_client.dart` 新增纯函数 `buildBriefingGenerateBody`，空白 `city/province/district` 不再发送（旧版发空串会被服务端 400）；服务端 `briefings.ts` 地区字段由 `z.string().min(1)` 改为 `nullish()` 回退成员设置；新增 `server/scripts/check-briefing-request.mts` 6 项（空串/空白/null 回退、显式地区优先，离线假 LLM）与 `app/test/briefing_request_test.dart` 2 项，`location_region_test.dart` 旧空串断言改为省略字段；Flutter **287 项**全过；`flutter analyze` 0 error / 0 warning（72 条既有 info） |
| 1.4.8 发布包 | ✅ `release/1.4.8/`：`LifeOS-1.4.8.apk`（61,831,118 字节，`1.4.8+9`，SHA-256 `872131c2…f2bf1f`）+ 47 文件离线服务端包（206,833 字节，SHA-256 `d6d0a14c…0577dab`，仅 JS/SQL/部署脚本，无密钥）+ `SHA256SUMS` + `部署与验收.md` + `screenshots/{home_148,briefing_148}.png`；`install.sh` 沿用 1.4.7 流程（备份 `/data/pre-1.4.8-<ts>.db`、空库冒烟要求 1.4.8）；`rollback.sh` 新增保护：上一版覆盖层引用的 `upgrade-1.4.x` 目录已被清理时自动移除失效覆盖层、回退内置镜像（真机三场景模拟通过）；**APK 1.4.8 已安装真机并核对 `versionName=1.4.8`**；服务端离线包已备好，**本轮未操作线上服务器** |
| 1.4.9 家庭厨房 | ✅ 新 `app/lib/pages/kitchen_page.dart`（库存/菜谱/餐单三页签、识图入库确认、缺料分析「看缺什么」、别名与批量入库）、`app/lib/utils/kitchen.dart`、`app/test/kitchen_test.dart` 21 项；服务端新 `src/lib/kitchen.ts`（别名多跳归一/本地匹配/AI 归一与回退/缺料入购物车去重/批量入库）、`src/routes/kitchen.ts`（`GET /api/kitchen/recipes/:id/missing`、`POST /api/kitchen/recipes/:id/add-missing-to-shopping`、`POST /api/kitchen/pantry/batch`）、4 个共享资源（`pantry-items`/`recipes`/`meal-plans`/`ingredient-aliases`）、3 个 AI 数据域（pantry/recipes/meals）、2 个工具与 pantry/recipe 动作、pantry 识图；`check-kitchen.mts` **71 项**专项验证全过，`check-recognize.mts` 42 项、`check-ai.mts` 40 项、`check-ai-plan.mts` 41 项；全部功能面板新增「家庭厨房」入口；真机安装后修复按钮折行（flex 5/4 + 收紧内边距）并重打 APK |
| 1.4.9 发布包 | ✅ `release/1.4.9/`：`LifeOS-1.4.9.apk`（62,503,586 字节，`1.4.9+10`，SHA-256 `130f4353…a10071`）+ 49 文件离线服务端包（220,232 字节，SHA-256 `b3491c32…2dbd0c`，仅 JS/SQL/部署脚本，无密钥）+ `SHA256SUMS` + `部署与验收.md` + `screenshots/{home_149,kitchen_149,kitchen_recipes_149,kitchen_meals_149}.png`；`install.sh` 沿用 1.4.7/1.4.8 流程（备份 `/data/pre-1.4.9-<ts>.db`、空库冒烟要求 1.4.9，含 `rollback.sh` 失效覆盖层保护）；**APK 1.4.9 已安装真机并核对首页与家庭厨房三个页签**；服务端离线包已备好，**本轮未操作线上服务器** |
| 1.5.1 数据可靠性与运维 | ✅ 增量同步游标（`sync_cursor_v1`）、离线写队列 `app/lib/services/outbox.dart`、单资源容错 + 字段级缓存、回收站页 `recycle_bin_page.dart`、成对备份 `server/src/db/backup.ts`（`.db` + `-uploads.tar.gz`，`BACKUP_KEEP` 默认 14）、恢复脚本 `server/src/restore.ts` → `dist/restore.js`（34 项恢复演练，见 `docs/恢复演练.md`）、`deploy/versions.py --check/--set`（8 文件 19 处，`--check` 通过）；`compose.patch.yml` 挂载 `./backups:/data/backups` |
| 1.5.1 界面重构 | ✅ `app/lib/theme/tokens.dart` + `widgets/common/` 通用组件、首页信息层级与空态、全部功能面板搜索框/分组图标/最近使用（新入口：足迹地图、专注计时、家庭厨房、家庭相册、回收站、日历订阅）、家庭页家庭协作卡 + 足迹卡 + 三页签、足迹页重做（`travel_page.dart` 记录列表/统计条/只读地图卡/年度时间线/全屏编辑 `trip_editor_sheet.dart`）、`calendar_subscribe_page.dart`、`focus_page.dart`（专注计时） |
| 1.5.1 记账与家庭协作 | ✅ 周期账 `recurring_rules` + `recurring_page.dart`（每日 00:10 生成、幂等去重、`POST /api/recurring/run` 补当天）、CSV 导入 `POST /api/transactions/import`（`import-csv.ts`，≤2000 行/批，原生文件选择、结果弹层）、疑似重复合并（`ledger_duplicates.dart`）、AA 结算（`transactions.split_json`、`ledger_aa.dart`、`aa_settlement_page.dart`）、家庭相册 `family_photos` + `family_album_page.dart` + `POST /api/uploads/photo`（≤5MB）、专注计时 `focus_sessions`、ICS `GET /api/export/ics` + Web 看板 `GET /dashboard`（`lib/ics.ts`、`routes/export.ts`、31 项专项验证） |
| 1.5.1 发布包 | ✅ `release/1.5.1/`：`LifeOS-1.5.1.apk`（63,211,066 字节，`1.5.1+12`，SHA-256 `83630bb0…40ce21`）+ 56 文件离线服务端包（257,344 字节，SHA-256 `33f80cf5…137000`，仅 JS/SQL/部署脚本，无密钥）+ `SHA256SUMS` + `部署与验收.md` + `screenshots/{home_151,family_hub_151,all_functions_151,all_functions_151b,focus_151,ledger_151}.png`；`install.sh` 自动处理 1.4.1–1.4.9 旧 override、备份 `/data/pre-1.5.1-<ts>.db`、空库冒烟要求 1.5.1、含 `rollback.sh` 失效覆盖层保护；**APK 1.5.1 已安装真机并核对首页、家庭页、全部功能面板、专注计时与记账页**；服务端离线包已备好，**本轮未操作线上服务器** |
| 1.5.2 分享扩展修复 | ✅ 新增 `app/lib/services/shared_text_inbox_watcher.dart`（`SharedTextInboxWatcher` resumed 消费原生分享文本、防重入、异常不阻断；`showSharedSavedHintAfterFrame` 帧后弹「已存入收集箱」），`main.dart` attach/detach 与冷启动路径；`share_inbox_test.dart` **6 项**（Flutter 合计 **489/489**）；真机最终 APK 冷/热启动分享均弹「已存入收集箱」且收集箱可见；发布包 `release/1.5.2/`：`LifeOS-1.5.2.apk`（63,211,070 字节，`1.5.2+13`，SHA-256 `50c9ac73…76a8aa`）+ 56 文件离线服务端包（257,683 字节，SHA-256 `ed1634a7…7ba2d9`）+ `SHA256SUMS` + `部署与验收.md` + `screenshots/{share_toast_152,share_inbox_152}.png`；服务端仅版本/changelog 变化；`install.sh` 修订：旧覆盖层识别从仅 `upgrade-1.4.` 放宽为任意 `upgrade-X.Y.Z/dist:/app/dist:ro`（修复从 1.5.1 升级时被误判为非 LifeOS override 而中止，1.5.1 覆盖层备份到 `previous-override.yml`）；**本轮未操作线上服务器**（用户已执行 1.5.1 升级；1.5.2 初版脚本被 1.5.1 覆盖层拦下后已修复重打包，待重新上传） |

## 架构

```
lifeos/
├── server/          Fastify + TypeScript + SQLite(WAL)
│   ├── src/
│   │   ├── db/            schema、连接/迁移、备份
│   │   ├── auth/          每人独立 API Key 鉴权与首次管理员引导
│   │   ├── routes/        resources、sync、ai、actions、ai-settings、briefings、export、media、geo、recognize、places、kitchen、import、recurring
│   │   ├── lib/           resources、sync、period、weekly-report、rules、briefing、search、citations、ai-data、ai-credentials、secret-box、ai-tools、ai-plan、geo、recognize、region、region-data、kitchen、ics、import-csv、recurring
│   │   └── jobs/          备份、简报、规则、周期账定时任务
│   ├── scripts/           verify.ts、regression.mjs、check-*.mts
│   ├── Dockerfile
│   └── README.md          接口文档与运维说明
├── app/             Flutter 客户端（Android）
├── deploy/          离线包打包脚本与 install/rollback
└── release/         按版本号的发布产物（1.4.1 … 1.5.2）
```

## 本地验证

```powershell
cd server
npm run build
npx tsx scripts/verify.ts          # 104 项：隔离、越权、幂等、软删、备份、迁移、导出
npx tsx scripts/check-ai-data.mts  # 73 项：21 域意图识别、领域隔离、预算装箱、缺表容错
npx tsx scripts/check-sync.mts     # 78 项：同步 keyset / after_seq 增量游标、并发翻页、旧库迁移幂等、回收站重启
npx tsx scripts/check-period.mts   # 27 项：账期、周报、月度洞察、规则时间窗
npx tsx scripts/check-briefing.mts # 18 项：天气、油价地区解析（含 GBK 夹具）、资讯去重、主题状态
npx tsx scripts/check-briefing-request.mts # 6 项：简报空地区回退成员设置、显式地区优先（离线假 LLM）
npx tsx scripts/check-ai.mts       # 40 项：引用、联网降级、回答策略、多提案、工具调用与回退、回执、提交与撤销
npx tsx scripts/check-ai-settings.mts  # 21 项：BYOK 加密落库、掩码、server/none 回退、URL/长度校验
npx tsx scripts/check-ai-plan.mts      # 41 项：规划场景推断、提示词约束、白名单过滤、配额锁、HTTP 全链路
npx tsx scripts/check-actions-batch.mts # 10 项：批量提交/幂等/撤销/部分失败/shopping/旧客户端兼容
npx tsx scripts/check-kitchen.mts      # 71 项：库存/菜谱/餐单数据基座、别名归一、缺料分析、批量入库、识图、AI 动作与路由
npx tsx scripts/check-export-ics.mts   # 31 项：ICS 转义/折行/时区、课程考试纪念日映射、Web 看板渲染与 token 鉴权
npx tsx scripts/check-import.mts       # 26 项：CSV 解析/编码/列映射、≤2000 行、去重、错误行回报
npx tsx scripts/check-recurring.mts    # 27 项：周期账规则、每日生成、幂等、手动补跑、权限
npx tsx scripts/check-photo-upload.mts # 17 项：家庭相册上传（大小/类型/存储/可见性）
npx tsx scripts/check-restore.mts      # 34 项：备份恢复往返、dry-run、拒绝损坏/路径穿越（见 docs/恢复演练.md）
npx tsx scripts/check-tx-migrate.mts   # 6 项：transactions 表安全重建与旧数据保留
npx tsx src/scripts/check-geo.mts      # 32 项：逆地理双源解析/降级/缓存/路由契约
npx tsx src/scripts/check-recognize.mts # 42 项：9 类识图白名单清洗/脱敏/配额与错误契约（含 pantry）
node scripts/regression.mjs        # 回归冒烟
npm run verify:http                # HTTP 端到端（需服务已启动）
```

```powershell
cd app
flutter analyze --no-pub          # 仅 101 条既有提示级规范项，0 error / 0 warning
flutter test --no-pub             # 489 项全部通过（1.5.1 为 483；1.5.2 新增分享热启动/冷启动提示 6 项）
flutter build apk --release
```

发布打包：1.5.1 同时升级客户端和服务端。APK 把 `app/build/app/outputs/flutter-apk/app-release.apk` 复制为 `release/1.5.1/LifeOS-1.5.1.apk`，核对 `aapt2` 版本与 SHA-256；服务端在 `server/` 执行 `npm run build` 后在根目录运行 `python deploy/package.py`，生成 `release/1.5.1/LifeOS-server-1.5.1-offline.tar.gz`（56 个文件，`upgrade-1.5.1/` 前缀，只收录编译后的 JS、SQL 与三个部署文件，并检查不含 `.env` / 密钥值）。改动版本号时需同步 `app/pubspec.yaml`、`app/lib/utils/app_version.dart` 的 `kAppVersion`、`server/src/app.ts` 三处版本与 changelog、`deploy/package.py`、`deploy/offline/{compose.patch.yml,install.sh,rollback.sh}`（或直接运行 `python deploy/versions.py --set X.Y.Z --build N`）。**不要发送整个工程目录或旧归档 `../lifeos.tgz`（其含 `.env`）。** 1.5.1 服务端升级只有两条命令：`scp` 上传离线包到 `/opt/lifeos/`，然后 `cd /opt/lifeos && tar -xzf LifeOS-server-1.5.1-offline.tar.gz && sh upgrade-1.5.1/install.sh`（脚本自动处理 1.4.1–1.4.9 旧 override，成功后自动删除归档；详见 `release/1.5.1/部署与验收.md` §2）。

## 快速开始（本地）

```bash
cd server
npm install
cp .env.example .env      # 填 LIFEOS_ADMIN_KEY（生成方法见文件内注释）
npm run dev
```

健康检查：`curl http://127.0.0.1:3000/healthz`

## 关键设计约束

| 约束 | 落点 |
| :--- | :--- |
| 每人独立 API Key | `members.api_key_hash`（只存 SHA-256），请求头 `X-API-Key` |
| 私有/共享数据隔离 | 服务端按 Key→成员→行过滤，客户端只做展示裁剪 |
| UUID 主键 + 软删除 | 业务表 `id` 客户端生成，`deleted_at` 软删 |
| 增量同步 | 新：`?after_seq=<change_seq>` 返回 `next_cursor`/`has_more`；旧：`?since=<updated_at>` 返回 `x-lifeos-cursor`/`next_offset` |
| 地区口径 | 天气/简报/油价/AI 共用 `member_settings.weather_city/province/district`；油价无法解析时明确失败，不回退北京/全国 |
| AI 联网 | 搜索只是增强：无结果/异常仍调用模型，引用编号只保留真实来源 |
| 幂等 upsert | 按 UUID 推送，`updated_at` 较新者胜 |
| 一致性导出 | keyset 分页 + 延迟读事务，>2000 条（含并发增删）完整且排除软删行 |
| 时间口径 | 账期/周报/月度洞察统一北京时间半开区间；待办完成归 `completed_at` |
| AI 提案 | 提案独立落库 `ai_actions`，提交/撤销带 `proposal_id` 归属校验，回执保留 |
| 备份 | `VACUUM INTO` 一致性快照，每日 03:00 自动执行 |
| 家庭规模 | 单进程 SQLite，2 核 2G 足够，不引入 PG/Redis |

## 可见性矩阵

| 数据 | 可见性 | 实现 |
| :--- | :--- | :--- |
| 简报 / 账单 / 足迹 / 订阅 / 证件 / 大件 | 全家共享 | `shared` |
| 家庭厨房（库存 / 菜谱 / 餐单 / 食材别名） | 全家共享 | `shared` |
| 周期账规则 / 专注记录 | 各自私有 | `private`（`recurring_rules` / `focus_sessions`） |
| 家庭相册 | 全家共享 | `shared`（`family_photos`） |
| 目标 / 作息屏幕 / 收集箱 | 各自私有 | `private` |
| 待办 | 私有 + 共享事件行 | `hybrid` |
| 周报 / 简报 / 月度洞察 | 服务器生成，客户端只读 | `server` |

共享事件自动生成的待办（`owner_id` 为空）对全家可见，但普通成员不能手工创建无主待办。

## 阶段

- Phase 1：骨架 + 资讯流 + 4-Tab 客户端（**已完成**）
- Phase 2：财务 + 安卓原生采集（**已完成**，真机长周期验证待做）
- Phase 3：上云验证窗口（1.5.1 APK 已安装真机并核对首页、家庭页、全部功能面板、专注计时与记账页；1.5.1 离线服务端新增增量同步游标、回收站、周期账、账单导入、AA 结算、家庭相册、专注记录、ICS/看板与备份恢复，并保留 1.4.7 的每人独立 LLM Key、1.4.8 的简报修复、1.4.9 的家庭厨房；离线包已备好待你按 `release/1.5.2/部署与验收.md` §2 两条命令升级；1.5.2 修复分享热启动并补「已存入收集箱」提示，真机冷/热分享实测通过）
- Phase 4：转 99 元/年正式实例
- Phase 5：数据复盘与长期运行

## 环境依赖（本机已装到 D 盘）

| 组件 | 路径 | 版本 |
| :--- | :--- | :--- |
| Node.js | 系统 | v24.21.0 |
| Flutter | `D:\devtools\flutter` | 3.50.3 stable |
| JDK | `D:\devtools\jdk-17.0.13+11` | 17.0.13 |
| Android SDK | `D:\devtools\android-sdk` | API 34/35/36 |
| adb | `D:\platform-tools\adb.exe` | 真机序列号 `UANNW20624043938` |
| Python | 系统 | 用于 `deploy/package.py` |
