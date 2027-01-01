<div align="center">

<img src=".github/assets/banner.svg" alt="LifeOS — 自托管家庭生活操作系统" width="100%" />

<br />

[![GitHub Release](https://img.shields.io/github/v/release/asdsa15/project?style=flat-square&label=Release&color=2563EB)](https://github.com/asdsa15/project/releases)
[![Flutter](https://img.shields.io/badge/Client-Flutter%20%7C%20Android%20ARM64-02569B?style=flat-square&logo=flutter&logoColor=white)](#技术栈)
[![Fastify](https://img.shields.io/badge/Server-Fastify%205%20%7C%20TypeScript-0F172A?style=flat-square&logo=fastify&logoColor=white)](#技术栈)
[![SQLite](https://img.shields.io/badge/Storage-SQLite%20WAL-003B57?style=flat-square&logo=sqlite&logoColor=white)](#系统架构)
[![Docker](https://img.shields.io/badge/Deploy-Docker%20Compose-2496ED?style=flat-square&logo=docker&logoColor=white)](#快速开始)

<p>
  <strong>面向个人与小家庭（≤ 6 人）的自托管生活数字看板。</strong><br />
  将记账核对、今日概览、家庭协作、旅行足迹、随听随读与权限隔离的多模态 AI 助手收拢到同一套私有系统中。
</p>

<p>
  <a href="#核心功能">核心功能</a> &nbsp;·&nbsp;
  <a href="#系统架构">系统架构</a> &nbsp;·&nbsp;
  <a href="#技术栈">技术栈</a> &nbsp;·&nbsp;
  <a href="#快速开始">快速开始</a> &nbsp;·&nbsp;
  <a href="#构建与测试">构建与测试</a> &nbsp;·&nbsp;
  <a href="#离线部署与备份恢复">离线部署与备份</a> &nbsp;·&nbsp;
  <a href="#安全与隐私">安全与隐私</a>
</p>

</div>

---

## 为什么做 LifeOS

日常记录往往分散在记账软件、待办清单、聊天群、网盘、地图和各类云服务里，既难联动，数据也留在第三方平台。LifeOS 的目标是提供一套**轻量、可控、离线优先、家庭友好**的私有生活系统：

| 特性 | 设计取舍 |
| :--- | :--- |
| **数据主权** | 单机 SQLite (WAL) 存储，附件与每日 `VACUUM INTO` 快照同卷落盘，不依赖外部云数据库 |
| **离线优先** | 客户端基于 Drift 本地库 + Outbox 离线队列 + `change_seq` 单调增量同步，弱网/断网仍可读写 |
| **家庭隔离** | 按成员独立 API Key 与 `owner_id` 严格隔离私有数据，家庭共享按需显式开启并支持即时撤销 |
| **轻量易维** | 服务端容器内存上限 `512MB`，2 核 2G 宿主机即可稳定运行，内置健康检查与原子升级回滚脚本 |

---

## 核心功能

### 1. 今日看板与个性外观
- **Bento 状态带与可编辑首页**：聚合天气、油价、今日限行、在途快递与待处理焦点；支持卡片排序、尺寸切换、按需显隐与常用入口固定。
- **多套全局外观模板**：内置浅色 / 深色主题模板、强调色覆盖、四档字号与多场景模式（含长辈简洁首页与专注模式）。
- **Android 原生增强**：桌面小组件直达记账与待办、系统分享入收集箱、全部功能分组检索。

### 2. 智能记账与核对中心
- **自动采集与核对工作台**：Android 原生支付通知解析（`PaymentNotificationListener`），统一收拢待确认流水、缺金额事件与待核对事项。
- **排重与精准口径**：支持疑似重复识别与合并/恢复、普通支出与退款净额分离计算、周期账（`recurring_rules`）、CSV 批量导入。
- **家庭资金决策**：AA 结算、报销与售后待退款跟踪、订阅与大件折旧管理、未来 30 天资金日历。

### 3. 家庭协作与生活空间
- **实时家庭沟通**：基于 SSE 推送的家庭聊天与留言板，支持搜索定位、附图与离线待发状态提示。
- **家庭厨房与采购闭环**：食材库存、AI 识图入库、菜谱缺料分析与一键加入购物清单、周餐单、小票识别回填与差额采购核对。
- **日程、车辆与代办**：家庭共同空闲查询、任务与交接、快递代取提醒、车辆违章/保养/限行及证件保单到期提醒。

### 4. 旅行足迹与相册
- **离线矢量地图与 3D 球面**：内置中国省市离线矢量边界与着色器球面视图，按飞机/火车/自驾等交通方式绘制航线。
- **行程与可见性控制**：支持旅行照片 EXIF 回填，足迹支持私密 / 家庭可见性独立控制与同行成员标记。

### 5. 随听随读（音乐与阅读）
- **本地私有库**：支持本地音频与电子书（TXT / EPUB / PDF）导入至应用私有副本，自动识别 UTF-8 / UTF-16LE / GBK 编码并分章续读。
- **后台播控与自建源扩展**：基于 `just_audio` + `audio_session` 的 Android 后台媒体通知播控；服务端可选接入自建 **Navidrome / Subsonic**、自定义音乐 API、**OPDS 1.2**（Calibre-Web / Kavita / Komga）以及公网电台与公版书库。

### 6. 权限隔离的多模态 AI 助手
- **Context Gateway**：按当前成员权限读取允许访问的生活域数据，支持多会话模式与上下文档位控制。
- **Function Calling 与识图回填**：支持工具调用、多提案批量确认与动作撤销、9 类业务表单与小票 AI 识图自动填表。
- **多模型路由与 BYOK**：服务端内置多 Profile 模型抽象层（能力矩阵、路由、灰度、影子审计与自动降级）；支持成员配置独立大模型 API Key（AES-256-GCM 加密存储）与滑动窗口 Token 配额控制。

---

## 系统架构

```mermaid
flowchart LR
    subgraph Android["Flutter Android 客户端 (Offline-First)"]
        UI["今日 / 记账 / 家庭 / 足迹 / 听读 / AI"]
        LocalDB["Drift 本地库 & Outbox 写队列"]
        Native["Kotlin 支付通知监听 / 桌面小组件 / 后台媒体服务"]
        UI <--> LocalDB
        Native --> LocalDB
    end

    subgraph Server["Fastify 5 私有服务端 (Node.js 22 + TypeScript)"]
        Auth["API Key 鉴权 & RBAC"]
        Sync["change_seq 增量同步 & SSE 事件流"]
        Domain["账本 / 核对 / 家庭 / 足迹 / 听读路由"]
        AI["Context Gateway & 多模型抽象层"]
        Cron["定时任务: 简报 / 规则 / 周期账 / 每日备份"]
        Auth --> Sync & Domain & AI
    end

    subgraph Storage["单机持久卷 (/data)"]
        DB[("SQLite (WAL)")]
        Uploads["本地附件 (uploads/)"]
        Backups["VACUUM INTO 快照 & 附件归档"]
    end

    subgraph Optional["可选外部集成"]
        LLM["OpenAI 兼容大模型 / BYOK"]
        Media["Subsonic / OPDS / 电台 / 快递"]
        Obs["Prometheus / OTel / Webhook"]
    end

    LocalDB <-->|"HTTPS JSON / SSE"| Auth
    Sync & Domain & AI & Cron <--> DB
    Domain <--> Uploads
    Cron --> Backups
    AI -.-> LLM
    Domain -.-> Media
    Server -.-> Obs
```

---

## 技术栈

| 层级 | 核心组件 | 说明 |
| :--- | :--- | :--- |
| **Android 客户端** | Flutter / Dart、Kotlin | 跨页面状态管理、原生支付通知采集与桌面小组件 |
| **本地存储与多媒体** | Drift、MapLibre GL、`just_audio`、ML Kit、`fl_chart` | 本地持久化、离线矢量地图、后台音频播放、OCR 识图与图表 |
| **私有服务端** | Node.js 22、TypeScript 5.7、Fastify 5、Zod | 强类型接口校验、SSE 实时事件、低开销单进程运行 |
| **数据与定时任务** | `better-sqlite3`（WAL）、`node-cron` | 单调同步游标、在线一致性快照备份与定时简报/周期账 |
| **部署与可观测性** | Docker Compose、Python 发布脚本、Prometheus / OTel | 多阶段精简镜像、原子离线升级回滚、可选指标与追踪 |

---

## 仓库结构

```text
.
├── app/                     Flutter Android 客户端
│   ├── lib/                 页面、业务服务、主题模板与组件
│   ├── android/             Kotlin 原生支付通知监听、桌面小组件与媒体服务
│   ├── shaders/             足迹球面片段着色器
│   └── test/                客户端单元测试与组件测试
├── server/                  Fastify + TypeScript + SQLite(WAL) 服务端
│   ├── src/
│   │   ├── auth/            独立 API Key 鉴权与管理员引导
│   │   ├── db/              Schema、自动迁移与成对备份
│   │   ├── routes/          业务接口（同步、账本、核对、AI、家庭、足迹、听读等）
│   │   ├── modules/         模块化领域逻辑（核对、共享、资产与财务扩展）
│   │   ├── lib/             核心领域服务、模型路由、隐私脱敏与审计
│   │   └── jobs/            备份、每日简报、规则与周期账定时任务
│   ├── scripts/             校验、版本对齐、监控探针与备份演练脚本
│   └── test/                服务端自动化测试（Node test runner）
├── deploy/                  版本号单一来源校验（versions.py）、离线打包（package.py）与升级脚本
├── docs/                    设计文档与恢复演练记录
├── .github/                 CI 工作流、安全策略与 Issue/PR 模板
├── docker-compose.yml       生产/局域网一键编排配置
└── .env.example             环境变量配置模板
```

---

## 快速开始

### 方式一：Docker Compose（推荐自托管）

**前置条件**：Docker Engine 与 Docker Compose v2。

1. **复制配置并生成管理员密钥**

```bash
cp .env.example .env
# 生成 ≥32 字符随机密钥，填入 .env 中的 LIFEOS_ADMIN_KEY
node -e "console.log(require('crypto').randomBytes(32).toString('base64url'))"
```

2. **启动服务**

```bash
docker compose up -d --build
```

3. **验证服务状态**

```bash
curl http://127.0.0.1:3000/healthz
curl http://127.0.0.1:3000/api/app/version
```

> 建议在公网主机上将 `.env` 中的 `BIND_HOST` 绑定到私有内网地址（如 Tailscale / WireGuard IP）或前置 HTTPS 反向代理，避免直接暴露 3000 端口。

### 方式二：本地源码开发

**服务端**（需要 Node.js `>=22`）：

```bash
cd server
npm install
cp .env.example .env    # 填写 LIFEOS_ADMIN_KEY 等必要配置
npm run dev
```

**Android 客户端**（需要 Flutter Stable SDK 与 Android SDK）：

```bash
cd app
flutter pub get
flutter run
```

<details>
<summary><strong>常用环境变量速览（完整项见 <code>.env.example</code> 与 <code>server/.env.example</code>）</strong></summary>

| 变量 | 必填 | 说明 |
| :--- | :---: | :--- |
| `LIFEOS_ADMIN_KEY` | 是 | 首次启动用于初始化管理员成员（≥32 字符随机串）；成员表非空后不再覆盖 |
| `LIFEOS_ADMIN_NAME` | 否 | 初始管理员显示名，默认 `我` |
| `BIND_HOST` | 否 | 宿主机监听地址，默认 `0.0.0.0`（生产推荐绑定私网 IP） |
| `LLM_API_KEY` / `LLM_BASE_URL` / `LLM_MODEL` | 否 | 兼容 OpenAI 协议的大模型配置；留空时自动关闭服务端默认 AI 能力 |
| `LLM_PROFILES` / `FEATURE_MODEL_MAP` | 否 | 多模型 Profile 与按功能路由/灰度/降级配置 |
| `MUSIC_SUBSONIC_URL` / `READER_OPDS_URL` | 否 | 可选接轨自建 Navidrome/Subsonic 音乐源与 OPDS 1.2 书库 |
| `METRICS_TOKEN` / `OTEL_EXPORTER_OTLP_ENDPOINT` | 否 | 可选 Prometheus 指标鉴权令牌与 OpenTelemetry 追踪端点 |

</details>

---

## 构建与测试

仓库以 `app/pubspec.yaml` 作为版本号单一来源，通过脚本强制对齐客户端、服务端与离线部署脚本版本。

```bash
# 1. 版本号一致性检查
python deploy/versions.py --check

# 2. 服务端类型检查、编译、测试与版本对齐
cd server
npm run typecheck
npm run build
npm test
npm run check:version

# 3. 客户端静态分析、测试与 ARM64 Release APK 构建
cd ../app
flutter analyze --no-pub
flutter test --no-pub --concurrency=4
flutter build apk --release --target-platform android-arm64 --no-pub
```

---

## 离线部署与备份恢复

### 服务端离线原子升级

在 `server/` 完成 `npm run build` 后，于仓库根目录生成离线升级包（仅打包编译产物 `dist/`、`schema.sql` 与升级脚本，并校验不包含 `.env` 或密钥）：

```bash
python deploy/package.py
```

产物输出至 `release/<version>/LifeOS-server-<version>-offline.tar.gz`（已加入 `.gitignore`，不提交进仓库）。上传至目标主机后执行原子升级：

```bash
tar -xzf LifeOS-server-<version>-offline.tar.gz
sh upgrade-<version>/install.sh
```

`install.sh` 会在切换运行层前自动完成 SQLite 在线备份、迁移预检与空库冒烟校验；若升级失败则自动回滚，也可手动回退：

```bash
sh upgrade-<version>/rollback.sh
```

### 成对备份与恢复演练

服务端定时任务与 `npm run db:backup` 会在备份目录生成成对的 `lifeos-<timestamp>.db`（`VACUUM INTO` 一致性快照）与 `lifeos-<timestamp>-uploads.tar.gz` 附件归档。

停服后可使用编译产物中的恢复工具先做 `--dry-run` 完整性校验再执行恢复（详细操作与演练输出见 [恢复演练记录](docs/恢复演练.md)）：

```bash
node server/dist/restore.js \
  --backup /data/backups/lifeos-<timestamp>.db \
  --data-dir /data \
  --force \
  --dry-run
```

---

## 安全与隐私

- **最小暴露鉴权**：每位成员持有独立 API Key，服务端仅持久化存储 SHA-256 哈希，不保存明文密钥。
- **按成员隔离边界**：账单、待办、健康、收集箱、AI 记忆等私有数据严格按 `owner_id` 隔离；跨成员共享均需本人显式授权，支持随时收回。
- **密钥加密与出站保护**：成员 BYOK 大模型密钥采用 `AES-256-GCM` 加密落库；AI 与识图链路包含敏感文本脱敏与权限检查。
- **仓库卫生**：`.env`、Android 签名配置（`key.properties` / `*.jks`）、数据库文件与构建产物均已在 `.gitignore` 中排除。

安全漏洞报告与披露流程请参阅 [SECURITY.md](.github/SECURITY.md)。
