# LifeOS（家庭生活操作系统）

面向**本人与家人（≤6 人）**的自托管生活数字看板：**Flutter Android 客户端** + **Fastify / TypeScript / SQLite (WAL) 私有服务端**。

- **当前候选版本**：**v2.5.18**（Android 客户端 `2.5.18+47` · 服务端 `2.5.18` · 本地构建日期 `2026-12-27`；Flutter 2806 项/服务端 387 项自动测试通过，服务端已上线且健康/版本核对通过；APK 尚未安装，业务流程与双机验收待完成）
- **本地发布产物**：`release/2.5.18/LifeOS-2.5.18-arm64.apk`、`release/2.5.18/LifeOS-server-2.5.18-offline.tar.gz`、`release/2.5.18/SHA256SUMS.txt`；发布说明、部署验收与校验详见 `release/2.5.18/`，远端版本在 [GitHub Releases](https://github.com/asdsa15/project/releases)。

---

## 核心特性

### 0. 2.5.18 本轮迭代（候选版，2026-12-27）
- **家庭安排**：共同空闲先确认参与和授权，合并排班/例外/课程/日程后最多三个候选；售后寄回、行前改签、换班与车辆取消先看三栏影响预览并校验版本。
- **家庭采购与提醒**：小票识别行回填当前采购；照上次买只带商品、规格和数量，预览后再更新待购；代取卡与包裹提醒按阶段合并，终态不重催，首页与家庭责任区可直达原记录。
- **记账与资金**：账目关联选择关联原账/另一笔/稍后核对，补导入预览、自动记账状态、单笔纠错和以后同类规则；报销与售后待退款分流，退款按已确认流水回原单。
- **快捷与个性化**：分享存入收集箱后可“查看”，语音只回填当前编辑框；首页设置标明本机/账号范围，恢复默认只清确认账号的本机偏好。
- **写能力开关**：采购、小票、导入、支付事件和 AI 写入按本人/指定成员/家庭控制，默认关闭；关闭时旧入口保持可用，撤销、纠错、只读不受影响。新客户端需在验证后逐步开启。

### 0.1 2.5.17 既有能力（历史迭代，2026-12-27）
- **首页与入口**：有到期或待确认事项时，首页顶部显示一张焦点卡，无事项恢复原布局；「我的」和家庭页增加家庭协作与计划入口。
- **家庭协作**：家庭任务、代办与车辆事项、闲置时间约人、两种来源的交接；新增提醒来源中心、收集箱整理状态和自动记账状态面板。
- **生活决策**：资金日历补充未来 30 天；家庭周报接入本周决策；行前准备清单；退换货与保修跟踪。
- **采购闭环**：新增「本次买了什么」采集、差额清单、收据确认/撤销和家庭结果页；保留原扫描与手工记账入口。
- **隐私边界**：聊天、识图、支付文本、健康与取件消息增加客户端出站检查，服务端聊天与识图接口增加对应校验和回归测试。

### 1. 今日看板与全局外观（v2.5.1）
- **首页概览**：首屏显示油价与出行入口，点「更多卡片」展开明细。点「我的常用」旁的「编辑」增减和拖动排序，点「首页布局」管理卡片。
- **行动联动**：按日期查看课程、排班和行程，按目标类型创建计划。里程碑按实际关联待办统计。收集箱原文可带入记账备注或行程解析，确认前不写入。
- **紧凑可滚动首页与 Bento 状态带**：顶栏单行化（侧栏、搜索、扫描、同步、全部功能），大字/窄屏自动折行；Hero 下方新增轻量 4 格 Bento 状态带（天气 / 油价 / 今日限行 / 在途快递），常规屏一行四格、窄屏与大字自动折成 2×2；保留卡片排序、尺寸、按需显隐、编辑撤销与下拉刷新。
- **全局外观模板**：三套浅色/深色主题方案直连 `MaterialApp`，支持模板预览、应用、恢复与强调色覆盖，以及四档字号与 5 种场景模式。
- **全部功能目录**：四列紧凑排布与固定分组栏（个人 / 家庭 / 学习与工作 / 管理），支持关键词搜索、长按查看说明与固定常用项。

### 2. 随听随读与生活规划（v2.4.1）
- **随听随读**：支持本地音乐/书籍导入（应用私有副本隔离、UTF-8 / UTF-16LE / GBK 编码自动识别与分章续读）、Android 后台媒体通知播放（`just_audio` + `audio_session`），以及服务端音乐/书库远端源（Subsonic / 自定义 API / Radio Browser / OPDS / Gutendex）。
- **生活规划与车辆**：车辆限行提醒、违章与保养记录、主动提示与心愿单。

### 3. 记账、待办与核对统一
- **记账与核对中心**：Android 原生支付通知解析、待确认流水与待办提醒统一核对，支持周期账（`recurring_rules`）、CSV 批量导入、疑似重复合并、AA 结算与预算趋势。
- **数据可靠性**：基于 `change_seq` 的单调增量同步、离线写队列（Outbox）、回收站恢复、SQLite `VACUUM INTO` 每日自动备份与成对恢复脚本（`dist/restore.js`）。

### 4. 家庭协作与足迹
- **家庭聊天与留言板**：实时/乐观消息发送、搜索定位、连接与待发状态。
- **家庭厨房**：食材库存、AI 识图入库、菜谱配料缺料分析与一键加入购物清单、周餐单。
- **家庭足迹与相册**：离线省界/地级市矢量地图、按交通方式航线、行程照片与私密/家庭可见性控制。

### 5. AI 助手与多模态
- **Context Gateway**：按成员权限隔离读取生活数据域，支持多模式（快速 / 研究 / 代理 / 纯净）与上下文档位控制。
- **多提案与工具调用**：支持 Function Calling 与动作回退、批量确认与撤销、9 类表单 AI 识图回填、LaTeX 公式渲染。
- **BYOK**：支持成员配置独立大模型 API Key（AES-256-GCM 加密落库），服务端默认 Key 兜底与功能组配额控制。

---

## 仓库结构

```text
.
├── app/             Flutter Android 客户端
│   ├── lib/         页面、服务、主题、组件与工具
│   ├── android/     Android 原生支付通知采集、桌面小组件与媒体服务
│   └── test/        客户端单元测试与组件测试
├── server/          Fastify + TypeScript + SQLite(WAL) 服务端
│   ├── src/
│   │   ├── db/      schema、迁移与备份
│   │   ├── auth/    独立 API Key 鉴权与管理员引导
│   │   ├── routes/  业务路由（同步、AI、厨房、足迹、随听随读、导出等）
│   │   ├── lib/     核心领域逻辑、外部源适配与审计
│   │   └── jobs/    备份、简报、规则与周期账定时任务
│   ├── scripts/     校验脚本与版本对齐检查
│   └── test/        服务端自动化测试（Node test runner）
├── deploy/          版本管理（versions.py）、离线打包（package.py）与 install/rollback 脚本
└── docs/            各版本设计文档、接口契约与恢复演练记录
```

---

## 快速开始

### 服务端（本地开发）

```bash
cd server
npm install
cp .env.example .env    # 配置 LIFEOS_ADMIN_KEY 等必要环境变量
npm run dev
```

健康检查：

```bash
curl http://127.0.0.1:3000/healthz
curl http://127.0.0.1:3000/api/app/version
```

### 构建与校验

```bash
# 版本号一致性检查（基准：app/pubspec.yaml）
python deploy/versions.py --check

# 服务端编译、测试与前后端版本对齐
cd server
npm run build
npm test
node scripts/check-version-align.mts

# 客户端静态分析、测试与 ARM64 Release 构建
cd ../app
flutter analyze --no-pub
flutter test --no-pub --concurrency=4
flutter build apk --release --target-platform android-arm64 --no-pub
```

---

## 离线服务端打包与部署

1. 在 `server/` 完成 `npm run build` 后，于仓库根目录执行：

```bash
python deploy/package.py
```

产物将生成在 `release/<version>/LifeOS-server-<version>-offline.tar.gz`（仅包含编译后的 `dist/`、`schema.sql` 与部署脚本，自动排除 `.env` 与密钥）。

2. 在 Windows PowerShell 中上传并触发服务器原子升级（按实际服务器地址替换 `<user>@<host>` 与目录）：

```powershell
scp "release\2.5.1\LifeOS-server-2.5.1-offline.tar.gz" <user>@<host>:/opt/lifeos/; if ($LASTEXITCODE -eq 0) { ssh <user>@<host> "cd /opt/lifeos && tar -xzf LifeOS-server-2.5.1-offline.tar.gz && sh upgrade-2.5.1/install.sh" }
```

`install.sh` 会在切换覆盖层前自动执行 SQLite 在线备份、迁移预检与空库冒烟检查；成功后自动清理上传归档，失败时自动回滚至上一覆盖层。如需手动回滚：

```bash
cd /opt/lifeos && sh upgrade-2.5.1/rollback.sh
```

---

## 安全与隐私说明

- 每位成员使用独立 API Key，服务端仅保存 SHA-256 哈希；私有数据按 `owner_id` 严格隔离。
- `.env`、Android 签名配置（`key.properties` / `*.jks`）、本地数据库与二进制发布包均已加入 `.gitignore`，不会进入代码仓库。
