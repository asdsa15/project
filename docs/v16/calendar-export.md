# 批次 0.8 · 订阅日历导出（iCalendar / ICS）

> 状态：已完成并通过验收（2026-12-20）。范围：服务端只读导出 + 预览 JSON + 验收脚本 + 本文档。
> 未改动：`schema.sql`、`db/index.ts`、Flutter、`pubspec`、真实数据库 / 真实 `.env` / 真实用户数据。

## 1. 交付物

| 文件 | 作用 |
| --- | --- |
| `server/src/lib/ics-export.ts` | 纯函数库：TEXT 转义与密钥脱敏、UTF-8 75 字节折行、日期/时区换算、RRULE 解析与区间命中、UID、VALARM、`buildIcs()`、`eventToPreview()` |
| `server/src/routes/calendar.ts` | `registerCalendarRoutes(app)`：`GET /api/calendar/export.ics` 与 `GET /api/calendar/export-preview`，只读查询 + 校验 + owner 隔离 + 响应头 |
| `server/src/app.ts` | 最小 3 处接线：`import { registerCalendarRoutes } from './routes/calendar.js'`；鉴权 hook 条件追加 `req.url.startsWith('/api/calendar/')`；`registerCalendarRoutes(app)`（位于 `registerReportRoutes(app)` 之后） |
| `server/scripts/check-calendar.mts` | 自包含验收脚本（临时 DB、临时端口注入、不联网） |
| `docs/v16/calendar-export.md` | 本文档 |

> 旧的 `server/src/lib/ics.ts` + `GET /api/export/ics`（课程/考试/家庭事件）原样保留，本功能是独立的“订阅与提醒”日历。

## 2. 接口

### 2.1 `GET /api/calendar/export.ics`

| 查询参数 | 说明 |
| --- | --- |
| `from` / `to` | `YYYY-MM-DD`（上海自然日，含首含尾）。都省略：`from=上海今天`、`to=from+89`（未来 90 天）。只给 `from`：`to=from+89`；只给 `to`：`from=to-89`。区间最多 730 天（`to-from+1 > 730` → 400）；`from>to` 或非法日期 / 不存在的公历日期（如 2026-02-30）→ 400。恰好 730 天允许。 |
| `types` | 逗号分隔：`subscriptions,reminders,anniversaries`；省略或空串 = 全部；未知类型 → 400；重复自动去重保序。 |
| `alarm` | `1d`（默认，`TRIGGER:-P1D`）· `1h`（`TRIGGER:-PT1H`）· `none`（不输出 `VALARM`）；其他 → 400。仅影响本次导出，不改库。 |
| `owner_id` | 可选。省略 = 当前 token 对应成员；指定自己 = 同省略；普通成员指定他人 → 403 `forbidden`；admin 可指定任意成员（不存在的成员 → 404 `not_found`）。 |
| `token` | 可选，仅作为**日历客户端订阅**的凭据（等价于 `X-API-Key` 请求头）。 |

**鉴权**：复用现有 `authenticate`（`X-API-Key` 或仅 GET 的 `?token=`，随后按现有 `sha256` 哈希查成员）。不带/错误 token → `401`，不返回任何日历内容；`token` 只在 GET 上被接受（POST 等不生效）。普通成员只能导出自己的私有数据；共享的 `subscriptions` 对登录成员都可见。admin 不指定 `owner_id` 时只导出共享订阅，不夹带任何人的私有提醒/周年。

**成功响应头**

```
Content-Type: text/calendar; charset=utf-8
Content-Disposition: attachment; filename="lifeos.ics"
Cache-Control: private, no-store
X-Content-Type-Options: nosniff
X-LifeOS-Calendar-Events: <导出事件数>
X-LifeOS-Calendar-Skipped: <被跳过的行数>
X-LifeOS-Calendar-Warnings: <逗号分隔的通用 warning 代码，或 none>
```

正文为 UTF-8 的 ICS 文本，`\r\n` 行结束，无 BOM。错误统一为 JSON `{ "error": "...", "message": "..." }`（400 `bad_request` / 401 / 403 `forbidden` / 404 `not_found` / 500 `internal_error`）。

### 2.2 `GET /api/calendar/export-preview`

与导出相同的鉴权、权限和查询参数（`types` / `from` / `to` / `alarm` / `owner_id`），返回 JSON 供 App 预览：

```json
{
  "format": "json",
  "generated_at": "2026-12-20T10:59:22.000Z",
  "range": { "from": "2026-10-01", "to": "2026-12-31" },
  "types": ["subscriptions", "reminders", "anniversaries"],
  "alarm": "1d",
  "owner_id": "m-alice",
  "counts": {
    "events": 14,
    "skipped": 5,
    "by_type": { "subscriptions": 6, "reminders": 4, "anniversaries": 4 },
    "warnings": ["anniversaries_row_skipped", "reminders_row_skipped", "subscriptions_row_skipped"]
  },
  "events": [
    {
      "uid": "subscription-sub-monthly@lifeos",
      "type": "subscription",
      "summary": "订阅续费：Netflix 会员",
      "all_day": true,
      "start": "2026-11-05",
      "rrule": "FREQ=MONTHLY",
      "description": "金额：68.5 CNY\n续费周期：每月\n下次续费：2026-11-05\n备注：家庭套餐",
      "categories": ["订阅"],
      "alarm_minutes": 1440,
      "alarm_trigger": "-P1D"
    }
  ]
}
```

预览不返回任何原始数据库行 / 归属列 / 密钥列；定时提醒为 `all_day:false`，带 `start`（UTC `YYYYMMDDTHHMMSSZ`）与 `start_utc_iso`。`counts.events` 与 ICS 中 `VEVENT` 数一致。

## 3. 数据源映射（全部只读，列按 `PRAGMA table_info` 动态探测）

区间语义：把事件的发生时刻（全天 → 上海当日 `00:00`；定时 → 绝对时刻）与该区间 `[from 00:00 +08:00, to+1 00:00 +08:00)` 求交，有交集才导出。**全天事件的 `DTSTART` 保留原始日期**（例如 2020-01-31 的月付订阅），靠 `RRULE` 在区间内命中，而不是截断到 `from`。

### 3.1 `subscriptions`（共享；只导出未软删）

- 必填：`id`、`name`、`next_billing_date`（也接受 `billing_date` 等别名）。缺表 → warning `subscriptions_table_missing` 并跳过；缺关键列 → `subscriptions_incompatible`。
- `deleted_at IS NULL`；`is_active = 0` → 不导出，计入 `skipped`。
- 周期 `billing_cycle`（也接受 `cycle` / `billing_period`）：`monthly → FREQ=MONTHLY`；`quarterly → FREQ=MONTHLY;INTERVAL=3`；`yearly` / `annually` → `FREQ=YEARLY`；`weekly → FREQ=WEEKLY`；`daily → FREQ=DAILY`；一次性（`once` / `one_time` / `none` / 空）→ 无 `RRULE`；未知周期 → 仍导出单次 + warning `subscriptions_unknown_cycle`。
- 可选列：`currency` / `currency_code`（列缺失或为空时不追加币种，没有硬编码默认币种），`note` / `notes` / `remark` / `remarks` / `memo`。
- 输出：`SUMMARY:订阅续费：<名称>`；`DTSTART;VALUE=DATE:<到期日>`、`DTEND;VALUE=DATE:<次日>`、`TRANSP:TRANSPARENT`、`CATEGORIES:订阅`；`DESCRIPTION` 为多行：`金额：<amount> [<currency>]`（仅当金额非空）/ `续费周期：<中文或原值>`（仅当 `billing_cycle` 非空；未知周期显示截断后的原值并告警）/ `下次续费：<日期>`（始终有一行）/ `备注：<备注>`（仅当有备注）；`VALARM` 按 `alarm` 参数。
- 日期非法或缺名称 → 不导出，计入 `skipped`，warning `subscriptions_row_skipped`。

### 3.2 `reminders`（可选表，当前 `schema.sql` 无此表）

- 缺表 → warning `reminders_table_missing`，跳过不报错。
- 表存在时探测：必要 `id`；标题列 `title` / `name` / `summary` / `content`；时间列优先顺序 `due_date` → `remind_at` → `reminder_time` → `due_at` → `remind_time` → `remind_date`；缺任一 → `reminders_incompatible`。
- 归属列 `owner_id` / `member_id` / `created_by` 存在则只取 `= 目标成员`；不存在则视为共享 + warning `reminders_shared_no_owner`（以防旧表没有归属列时漏导或越权乱导，文档明示）。
- 完成列 `is_done` / `done` / `completed` / `is_completed` 为真（或非 0）→ 不导出并计入 `skipped`。
- 软删列 `deleted_at` 存在 → `IS NULL`。
- 可选 `note` / `notes` / `description` / `remark` / `content` / `body`（若 `content` 已被标题占用则备注用 `body`/`description`）。
- 时间解析：`YYYY-MM-DD HH:MM[:SS]` / `YYYY-MM-DDTHH:MM[:SS]`（无时区）按 **Asia/Shanghai (+08:00)**；带 `Z` 或 `±HH:mm` / `±HHmm` 偏移按绝对时刻换算为 UTC。输出 `DTSTART:<YYYYMMDDTHHMMSSZ>`（**不输出 `DTEND`**，RFC 5545 中 DATE-TIME 缺省时长为 0，仅作时间点标记）、`CATEGORIES:提醒`、`UID:reminder-<id>@lifeos`。
- 缺标题或时间非法 → `reminders_row_skipped` + `skipped`。

### 3.3 `anniversaries`（私有，仅本人；由 anniversary 模块幂等建表）

最终列（`anniversary-plus` 确认）：`id, owner_id, title, kind, target_date, repeat_rule, calendar_type, remind_days, milestones, note, created_at, updated_at, deleted_at`。

- 缺表 → `anniversaries_table_missing`，跳过不报错（即使 anniversary 模块未启用）；缺列 → `anniversaries_incompatible`；仅 `owner_id = 目标成员 AND deleted_at IS NULL`（admin 代查时按被指定的成员过滤）。
- `kind`：`birthday → 生日`、`countdown → 倒数日`、其余 → `纪念日`。`countdown` 不论 `repeat_rule` 一律单次（无 `RRULE`）。
- `repeat_rule`：`none` / `once` / 空 → 单次；`yearly → FREQ=YEARLY`、`monthly → FREQ=MONTHLY`、`weekly → FREQ=WEEKLY`、`daily → FREQ=DAILY`；其他 → 单次导出 + warning `anniversaries_unknown_rule`。`calendar_type` 当前只有 `solar`，不读取 `remind_days` / `milestones`。
- 输出：`SUMMARY:<标题>`，`DTSTART;VALUE=DATE:<target_date>`，`DTEND;VALUE=DATE:<次日>`，`TRANSP:TRANSPARENT`，`CATEGORIES:纪念日`，`DESCRIPTION:类型：<生日|纪念日|倒数日>\n备注：<note>`（无备注时不带备注行），`UID:anniversary-<id>@lifeos`，`VALARM` 按 `alarm`。
- 2/29：`DTSTART` 保留原日期（如 2024-02-29）+ `RRULE:FREQ=YEARLY`，由 RFC 5545 客户端在平年按 2/28（或跳过）解释；服务端不重写日期。
- 缺标题或 `target_date` 非法（如 2026-13-45）→ `anniversaries_row_skipped`。

### 3.4 warning 代码

`subscriptions_table_missing` · `subscriptions_incompatible` · `subscriptions_row_skipped` · `subscriptions_unknown_cycle` · `reminders_table_missing` · `reminders_incompatible` · `reminders_shared_no_owner` · `reminders_row_skipped` · `anniversaries_table_missing` · `anniversaries_incompatible` · `anniversaries_row_skipped` · `anniversaries_unknown_rule`。只输出代码，不含行内容 / SQL / 字段值；通过统计响应头或预览 `counts` 暴露，不进 ICS 正文。

## 4. iCalendar 生成规范（`server/src/lib/ics-export.ts`）

- **结构**：`BEGIN:VCALENDAR` / `VERSION:2.0` / `PRODID:-//LifeOS//Calendar Export 1.6//ZH` / `CALSCALE:GREGORIAN` / `METHOD:PUBLISH` / `X-WR-CALNAME:LifeOS 订阅与提醒` / `X-WR-TIMEZONE:Asia/Shanghai` / `REFRESH-INTERVAL;VALUE=DURATION:PT1H` / `X-PUBLISHED-TTL:PT1H`，随后 0..N 个 `VEVENT`，`END:VCALENDAR`。每个属性行与组件分隔符都是 `\r\n`；全文以单个 `\r\n` 结尾。**不使用 VTIMEZONE**：全天用 `VALUE=DATE`，定时用 UTC `Z` 时间，避免时区组件差异。`REFRESH-INTERVAL`/`X-PUBLISHED-TTL` 只是给日历客户端的建议拉取间隔，服务端没有定时任务。
- **UID**：`<type>-<id>@lifeos`（type 单数：`subscription` / `reminder` / `anniversary`）。资源 id 只允许 `[A-Za-z0-9._@-]`，其他连续字符替换为 `_`，去掉首尾 `_` 并截断到 96 字符（空则 `unknown`）；若净化结果与原 id 不同或原 id 超过 96 字符，追加 `-sha1(原始id).slice(0,8)` 防撞车。同一资源重复导出 UID 恒定；排序按（起始日，UID），同一批数据两次导出除 `DTSTAMP` 外逐字节一致。
- **DTSTAMP**：每次生成取当前时刻 `YYYYMMDDTHHMMSSZ`（UTC），全文件同一值（`buildIcs` 的 `now` 可注入，便于测试）。
- **日期**：UTC 时间 `YYYYMMDDTHHMMSSZ`；日期 `YYYYMMDD`。全天事件 `DTSTART;VALUE=DATE`，`DTEND;VALUE=DATE` 为次日。秒级以下截断；`utcStamp` 固定宽度。
- **RRULE**：白名单 `FREQ` + `INTERVAL`（≥1）+ `COUNT`（≥1）+ `UNTIL`（UTC 时间或日期），字段顺序固定 `FREQ;INTERVAL;COUNT;UNTIL`；`COUNT` 与 `UNTIL` 不同时出现；任何不认识的片段 / 控制字符 → `normalizeRrule` 返回 `null`，`buildIcs` 抛错（路由层只会传入已归一化值），不会原样拼接。输入别名：`daily, weekly, monthly, quarterly, yearly, annually, annual`。
- **EXDATE**：事件对象支持 `exdates?: string[]`（`YYYY-MM-DD`，**仅全天事件**；给定时事件传 `exdates` 会抛错）；库函数 `firstOccurrenceInRange` 计算命中时会排除这些日期并取下一次命中；输出 `EXDATE;VALUE=DATE:<逗号分隔日期>`。当前三个数据源都不产生 EXDATE——属底层能力，未接 UI/数据列。
- **出现次数计算**：月/年重复按日历月推进，`DTSTART` 的“日”在短月不存在时跳过该期（1/31 的月付在 2 月不出现，3/31 再出现；2/29 生日只在闰年出现），`COUNT` 只计真实存在的日期；上限 1000 次防止死循环。一次性事件仅当日期在区间内才导出。这也意味着 1/31 的月付在 2 月不会由本服务“补到 2/28”。
- **VALARM**：`BEGIN:VALARM` / `ACTION:DISPLAY` / `DESCRIPTION:提醒：<摘要>`（转义后；事件带 `alarmText` 时用自定义文案，路由不设置）/ `TRIGGER:<偏移>` / `END:VALARM`；偏移相对 `DTSTART` 提前：`1440 → -P1D`、`60 → -PT1H`、`0 → PT0S`；一般规则为整天数 `-P<N>D`、整小时 `-PT<N>H`、其余分钟 `-PT<M>M`；范围 0..43200 分钟，越界抛错；`alarm=none` 时不输出 `VALARM`。全天事件的 `-P1D` 按 RFC 相对全天开始时刻计算（即前一日触发）。
- **TEXT 转义**（SUMMARY / DESCRIPTION / CATEGORIES / VALARM DESCRIPTION / CALNAME）：先规范化换行（`\r\n`、`\r` → `\n`），去除所有 C0 控制字符（含 `\0`、`\t` 等，换行在下一步处理）、`DEL(0x7F)` 与 C1 控制字符（`0x80–0x9F`）；再按顺序：`\` → `\\`、`;` → `\;`、`,` → `\,`、换行 `\n` → 字面 `\n`。因此用户输入里的 CR/LF 永远不可能变成真实换行或新的 `SUMMARY:` / `BEGIN:` 行；文本里也不会出现裸的 `\r`/`\n`。
- **密钥脱敏**（`redactSecrets`，在转义前对 SUMMARY/DESCRIPTION 等文本执行）：`sk-…` 形 token、`password:` / `passwd:` / `pwd:` / `secret:` / `token:` / `api_key:` 等的值、`Bearer <token>`、PEM 私钥块 → `[已隐藏]`（`sk-live…` 等整段替换）。金额、币种、普通备注保留。不做“看起来像密钥”的过度猜测，避免破坏正常备注。
- **折行**：`foldIcsLine` 以 UTF-8 **字节** 计，物理行 ≤ 75 octets；第 1 行最多 75 字节，续行以 1 个空格开头、后续内容最多 74 字节；按 Unicode 码点切分，中文 / emoji（代理对）不会被截断；`unfold` 去掉 `\r\n` + 单个空格后与逻辑行完全一致。恰在 75 字节边界不产生多余空续行。输入含裸 CR/LF 直接抛错（防误用）。
- **UTF-8**：库返回 JS 字符串，路由以 UTF-8 写出并声明 `charset=utf-8`；无 BOM。

## 5. 验收

环境：Windows / Node（tsx），工作目录 `D:\AI AL\lifeos\server`。

```powershell
cd 'D:\AI AL\lifeos\server'
npx tsx scripts/check-calendar.mts      # 退出码 0
npx tsc --noEmit                        # 退出码 0（全仓 TypeScript 零错误）
```

**真实结果（2026-12-20 复跑）**

- `check-calendar.mts`：**51 通过，0 失败**；输出末尾 `日历导出验收：51 通过，0 失败`，`exit=0`。
- `tsc --noEmit`：`tsc_exit=0`，无任何错误（含并行代理新代码）。
- 脚本用 `mkdtempSync(join(tmpdir(), 'lifeos-check-calendar-'))` 建临时 DB（`DB_PATH` 等 env 在动态 `import` 前设置），通过 `buildApp()` + `app.inject()` 走真实路由与鉴权；结束时关闭 app/DB 并删除临时目录。不触碰真实数据库 / `.env` / 用户数据。

**测试分布（51 项）**

- `[A]` 纯函数（15）：TEXT 转义、控制字符剔除、脱敏、折行边界（中文+emoji+反斜杠、恰 75 字节、CR/LF 抛错）、UTC 换算（naive→上海、Z/偏移）、公历日期校验、RRULE 白名单/别名、RRULE 展开（1/31、闰年 2/29、COUNT）、区间命中与 EXDATE、VALARM TRIGGER、UID 稳定性与净化加哈希、空日历、最小事件渲染、`buildIcs` 非法输入抛错。
- `[B]` 鉴权与隔离（12）：无 token/无 key → 401、错误 token/Key → 401、预览同样 401、`?token=` 与 `X-API-Key` 均可用、普通成员指定他人 `owner_id` → 403 且不泄露 Bob 数据、POST 后带 token 不返回 200、Alice 导出不含 Bob 私有提醒/生日、Bob 导出含自己私有数据与共享订阅、admin 省略 `owner_id` 只导出 6 个共享订阅、admin 显式代查 alice(14) / bob(8)、admin 指定不存在成员 → 404、成员指定自己 → 200。
- `[C]` HTTP 导出（21）：响应头（500 字节约）、ICS 基本结构 / CRLF / ≤75 字节 / 括号配对 / 版本头、DTSTAMP UTC + 每事件 1 个默认 VALARM、月付订阅字段、年付区间过滤 + YEARLY、季付 `INTERVAL=3`、长期月付保留原始 `DTSTART=2020-01-31` 靠 RRULE 命中 10/31 与 12/31、停用/软删/坏日期不导出、纪念日（none/countdown 单次、anniversary/birthday YEARLY）、2/29 生日仅闰年出现、提醒 UTC 换算、提醒区间边界（11-01 含 09:00 与 +08 的 00:00，不含 11-02）、CRLF 注入阻断、密钥脱敏、超长中文+emoji+特殊字符可还原、types 过滤（subscriptions 6 / reminders 4 / anniversaries 4 / 未知 400）、alarm 参数（1d/1h/none/非法 400）、from/to 校验（非法/倒序/>730 天 400、恰好 730 天 200）、默认 90 天与只给 from（`to=from+89`）、预览 JSON 与 ICS 一致、重复导出稳定（除 DTSTAMP 外逐字节一致）。
- `[D]` 缺表与空数据（3）：删除 `reminders` / `anniversaries` 表后不报错（只记 missing warning + `subscriptions_row_skipped`，仍导出 6 个订阅）；全部数据源为空/缺表 → 200 + 合法空日历（0 个 VEVENT，仅标准头）；表存在但缺关键列 → `*_incompatible` warning 不报错。

**关键断言数字**：区间 `2026-10-01..2026-12-31` 下，初始 15 行数据中 Alice 导出 **14** 个事件（订阅 6 / 提醒 4 / 纪念日 4），跳过 **5** 行（停用订阅、坏日期订阅、已完成提醒、坏时间提醒、坏日期纪念日）；Bob 导出 8 个（6 共享订阅 + 自己 1 提醒 + 1 生日）；admin 省略 owner 为 6（仅共享订阅）。第 1 轮脚本暴露的实现偏差（已完成提醒未计入 `skipped`）已修复后复跑至 51/0。

**手工验证示例**

```powershell
$env:X_API_KEY='<某成员或管理员的 API Key>'
curl.exe -sS -D - "http://127.0.0.1:<port>/api/calendar/export.ics?from=2026-10-01&to=2026-12-31&types=subscriptions,reminders,anniversaries&alarm=1d" -H "X-API-Key: $env:X_API_KEY"
curl.exe -sS "http://127.0.0.1:<port>/api/calendar/export.ics?token=<API Key>&from=2026-10-01&to=2026-12-31" -o lifeos.ics
curl.exe -sS "http://127.0.0.1:<port>/api/calendar/export-preview?token=<API Key>&types=subscriptions" 
```

## 6. 客户端订阅方式与风险

1. 在 LifeOS 里取得该成员的 API Key（即 `X-API-Key` 的值；桌面端设置里查看/重新生成由既有成员管理提供）。admin 若要订阅某成员的私有提醒/周年，在 URL 里显式加 `owner_id=<成员ID>`；普通成员无需也不能传他人 `owner_id`。
2. 组装订阅 URL：`http://<服务器地址>:8787/api/calendar/export.ics?token=<API Key>&types=subscriptions,reminders,anniversaries&alarm=1d`（`from`/`to` 可省略，默认未来 90 天；可显式拉长到最多 730 天，不过 iOS/Android 系统日历会按 `REFRESH-INTERVAL`/`X-PUBLISHED-TTL` 建议自行刷新，每次抓取都会用当前时间重新计算默认区间）。
3. iOS：设置 → App → 日历 → 日历账户 → 添加订阅日历，粘贴 URL；Android/Google 日历/Outlook/桌面日历：通过“从 URL 添加日历/订阅日历”。带 `token` 的 URL 形同密码，**不要**发到群里或公开；服务器的访问日志可能记录 URL（含 token），建议前置反向代理关闭/脱敏 query 日志。
4. 泄露处置：在 LifeOS 中轮换/重置该成员 API Key（旧 token 立即失效），然后在日历客户端里更新订阅 URL。`owner` 校验、`?token=` 仅 GET 生效、`Cache-Control: private, no-store` 减缓泄露面，但不能替代 HTTPS：远程访问请放在 HTTPS 反向代理之后，避免 token 明文过网。
5. 刷新时机由日历客户端决定（系统日历并非实时：通常每小时~每天拉取一次）；服务端每次请求实时生成，没有缓存、没有推送。删掉订阅日历不会影响 LifeOS 数据。

## 7. 已知边界与未做项

- **未做** CalDAV、双向同步、事件回写、推送通知、定时刷新任务（“订阅”刷新由客户端按 URL 拉取）；不做单条事件按 key 的订阅/退订。
- **未做** Flutter 侧 helper / 测试：属可选加分项，本次时间优先保服务端质量与验收；App 按本文档拼 URL 即可，需另立任务并补 `app/lib/services/` + 测试。
- **与既有功能的关系**：`app/lib/pages/calendar_subscribe_page.dart`（LifeOS 1.5.1 的“日历订阅（ICS）”页）目前展示的仍是旧地址 `…/api/export/ics?token=…`（课程 / 考试 / 家庭纪念日），本次未改动该页面；新日历是独立端点 `…/api/calendar/export.ics?token=…`（订阅 / 提醒 / 周年），两者共用同一套 `authenticate`，互不影响。既有 `scripts/check-export-ics.mts` 复跑仍为 **31 通过，0 失败**。若要让订阅页同时展示新地址，只需在 `_icsUrl` 旁追加一条 `$_base/api/calendar/export.ics?token=$_token`（未做，避免动 Flutter）。
- **未改** `schema.sql` / `db/index.ts`：`reminders` 表在仓库当前 schema 里不存在，导出器按列探测兼容“未来/其他模块建了提醒表”的情况并已验证；`anniversaries` 由 anniversary 模块幂等建表，未启用时自动跳过。`family_events`、课程、考试仍走旧 `/api/export/ics`，不并入本日历。
- `reminders` 若缺少归属列则按共享导出并告警（`reminders_shared_no_owner`），这是兼容旧表的折中，不是推荐设计。
- EXDATE 仅在纯函数层支持并测试，数据库没有排除日期列，因此 HTTP 导出当前不会产生 `EXDATE`；年/月/周重复不支持 `BYDAY`/`BYSETPOS` 等高级规则（白名单只放行 `FREQ;INTERVAL;COUNT;UNTIL`）。
- 月付/年付遇短月（31 号、2/29）按 RFC 语义跳过该期而非顺延；一次性订阅/倒数日只导出一次；`alarm` 只提供 `1d` / `1h` / `none` 三档，不读 `subscriptions.remind_days_before`；不读 `anniversaries.remind_days` / `milestones`。
- 提醒事件只输出 `DTSTART`（UTC `Z`）不输出 `DTEND`（缺省时长 0，仅作时间点标记）；`VALARM` 的 `DESCRIPTION` 固定为 `提醒：<summary>`（全天事件不写“提前一天几点”文案，以 `TRIGGER` 为准）；`DTSTAMP` 每次请求变化，因此两份导出仅 `DTSTAMP` 行不同，其余逐字节一致。
- 未做端到端真机/第三方客户端（Apple 日历、Google Calendar、Outlook）导入实测；RFC 合规由单元测试与结构断言保证（本机不联网）。
