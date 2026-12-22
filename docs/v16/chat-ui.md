# AI 聊天界面重做（v1.6 · 0.6）

> 对应总方案 §4「AI 聊天界面重做」（4.1–4.5）。纯 Flutter 端改造：不新增 pubspec 依赖、不改 `server/`、`main.dart`、`profile_page.dart`、`trends_page.dart`、Payment 相关文件，也未改 `app/lib/services/api_client.dart`。
> 原则：流式事件与提案确认契约原样保留；后端暂缺的 P1 能力只做本地可用实现（SharedPreferences），不伪造接口。

## 1. 交付内容

| 能力 | 位置 |
| --- | --- |
| 聊天页重做（文档流、额度、空态、输入区、阶段条、消息操作、智能滚动、对话设置面板） | `app/lib/pages/ai_chat_page.dart` |
| Markdown 扩展：代码块语言标签 + 复制 + 横向滚动、链接可点击、图片、嵌套列表/任务列表、引用与表格样式 | `app/lib/widgets/markdown_message_view.dart` |
| 纯逻辑（额度阈值/文案、阶段归类、追问拆分、反馈键、历史排序过滤） | `app/lib/utils/chat_format.dart`（新） |
| 空态分组能力卡与 AI 规划卡 | `app/lib/widgets/chat/chat_empty_state.dart`（新） |
| 阶段状态条（可展开过程明细） | `app/lib/widgets/chat/chat_stage_bar.dart`（新） |
| 额度提示条（仅 >80% 显示） | `app/lib/widgets/chat/chat_quota_banner.dart`（新） |
| 消息操作行与追问建议 chips | `app/lib/widgets/chat/chat_message_actions.dart`（新） |
| 胶囊多行输入区 + 附件 + 语音 + 场景 chips | `app/lib/widgets/chat/chat_composer.dart`（新） |
| 历史会话面板（搜索 / 置顶 / 重命名 / 删除确认） | `app/lib/widgets/chat/chat_history_sheet.dart`（新） |
| 对话设置面板（联网搜索 / 个人数据感知 / 文档模式 / 模型与连接入口） | `app/lib/widgets/chat/chat_settings_sheet.dart`（新） |
| 测试 | `app/test/chat_redesign_test.dart`（新，17 例） |

未触碰：`app/lib/services/api_client.dart`、`app/pubspec.yaml`、`server/**`、`app/lib/main.dart`、`profile_page.dart`、`trends_page.dart`、Payment 相关代码。

## 2. P0 完成项（逐条对照 §4.3）

### Markdown 补缺（仍为自研渲染器，未引入 `flutter_markdown`）
- **fenced code block**：识别 ```` ```lang ```` 与 `~~~`；顶部显示语言标签（无语言时显示「纯文本」），右侧复制按钮把**原始代码**写入剪贴板并提示「已复制代码」；代码正文等宽字体、`softWrap: false`，包在横向 `SingleChildScrollView` 中可左右滑动。Key：`md-code-block-$i`、`md-copy-code-$i`。
- **链接可点击**：`[]()`、裸 `http(s)://`、`<url>` 通过 `url_launcher` 的 `launchUrl` 打开；未安装浏览器/启动失败、抛异常或 600ms 内无结果时兜底为把 URL 复制到剪贴板，不崩溃。
- **图片渲染**：独立行 `![alt](url)` 与行内图片；支持 `https?://`（`Image.network`，可由页面传 `resolveImageUrl` / `imageHeaders`，聊天页用现有 `client.absoluteUrl` + `client.assetHeaders` 加载私有资源）、`file://` / Windows 绝对与相对路径（`Image.file`）、`data:image/...;base64`（`Image.memory`）；加载失败或路径不存在时显示占位（`broken_image` + alt / 「图片无法加载」），不抛异常。
- **嵌套列表**：按前导缩进（tab 记 2 空格，最多 6 层）逐层右移；支持无序（`- * + •`）、有序（`1.` `1、` `1)`）与任务列表（`[ ]` / `[x]`），续行缩进会并入上一项。
- **表格 / 引用**：保留原有横向可滚动表格；引用块加了主色淡底强调。
- **LaTeX 未破坏**：`$...$`、`$$...$$`、`\(...\)`、`\[...\]` 仍走原有 `MathBlock` / `math_view.dart`，`markdown_math_test.dart`、`math_view_test.dart` 全部通过。
- 说明：渲染器的 Material 导入由 `package:material_ui/material_ui.dart` 调整为 `package:flutter/material.dart`（`hide Divider`；`Divider` 仍来自 `material_ui` 以兼容既有 `find.byType(Divider)` 断言）。原因是本应用主题与 `ScaffoldMessenger` 来自 `flutter/material`，混用两个 Material 实现会导致代码块复制的 SnackBar 找不到宿主。聊天页调用的 `MarkdownMessageView` API 向后兼容（新增参数均可选）。

### AI 回复文档流 + 「气泡 / 文档」切换
- AI 回复：左对齐、无气泡、铺满消息列，左侧 28px 圆角小头像（主色浅底 + `auto_awesome` 图标）；正文由 `MarkdownMessageView` 渲染。
- 用户消息：保持右对齐小气泡（主色底、圆角 14、最大宽度约为屏宽 82%），图片仍以缩略图展示在气泡顶部。
- 对话设置面板新增「文档模式」开关（key `ai-pref-doc-mode`，默认开启）。关闭后 AI 回复包进 `surfaceContainerHighest` 底色、圆角 14、限宽 `屏宽 × 0.82` 的气泡容器（key `ai-msg-bubble-$i`）；偏好写入 `ai_chat_doc_mode`，下次进入恢复。

### 顶部瘦身
- 删除常驻额度条与「联网搜索 / 个人数据感知」两个 FilterChip。
- 额度仅在 `used / limit > 80%`（严格大于）时显示一行克制的 `ChatQuotaBanner`（key `ai-quota-warning`）：文案 `近N小时额度已用 X%`，X 至少 81%、最多 100%；同时显示 `已用 / 上限 tokens` 与细进度条（≥95% 时进度条用 error 色）。80% 整不提示。
- 联网搜索、个人数据感知移入 AppBar 的「对话设置」面板（key `ai-chat-chat-settings`），开关 key `ai-pref-web-search`、`ai-pref-personal-data`，**默认均为开启**（方案 §4.3 / v3 §7.6）。偏好键：`ai_web_search`、`ai_use_personal_data`。面板内「模型与连接设置」ListTile（key `ai-chat-settings`）跳转到原 `AiSettingsPage` 并刷新会话配置。

### 横幅换色
- 未配置大模型横幅：`tertiaryContainer` → `primaryContainer` / `onPrimaryContainer`，保留 key `ai-llm-not-configured-banner` 与文案「尚未配置大模型 · 去设置」，点击仍打开设置。
- 错误横幅同样改为 `primaryContainer` + 信息图标；`_error` 状态、`_showErrorSnack` 的 SnackBar 文案与「去设置」引导逻辑不变。

### 空态重做
- 居中问候：「你好，我是小账」（人设名「小账」）+ 副文案「记账、待办、预算和课表，都可以直接用一句话问我」。
- 分组能力卡 4 组：记账（3 条）、待办（3 条）、查询（3 条）、健康（2 条），每条示例问句都是 chip（key `ai-empty-prompt-<组>-<序号>`），点击直接调用现有 `_send(text:)` 发送。
- 「AI 规划」3 张卡（key 沿用 `ai-plan-week` / `ai-plan-budget` / `ai-plan-meal`）：点击走既有 `client.streamAiPlan(...)`，`scene` 分别为 `week` / `budget` / `meal`，发送文本与原实现一致（「这周怎么安排」「这个月为什么超支」「今晚吃什么」）。
- 删除了「LifeOS AI 助手（流式对话）」「历史对话加密同步在你的私有服务器上…」等工程口吻文案。空态不显示场景 chips，进入对话后显示。

### placeholder 清理
- 输入框 placeholder 只保留「发消息…」，不再在输入框里塞操作教程。

## 3. P1 完成项（逐条对照 §4.4）

- **流式输出**：正文末尾显示静态光标 `▊`（key `ai-stream-cursor`，主色加粗；不使用无限重复动画，避免 `pumpAndSettle` 卡住与无谓重绘）。
- **智能自动滚动**：`_scrollCtrl` 监听滚动位置；距底 ≤140px 视为在底部并恢复跟随；用户上滑（`userScrollDirection != idle` 且不在底部）后取消跟随，后续 delta 不再抢滚动，并在输入区上方显示胶囊按钮「有新内容 · 回到底部」（key `ai-jump-bottom`）；点按后回到底部并恢复跟随。用户停留在底部时新内容到达会 `jumpTo(maxScrollExtent)` 贴底。收尾（done / finally）后也会再量一次，避免新增的操作行/追问/来源改变高度后留白。（未实现「有选中文本时不滚」的判断，见 §6。）
- **阶段状态条**：`ChatStageBar`（key `ai-stage-bar`）替代正文为空的「思考中…」：
  - 初始：`thinking`（正在思考…）或规划请求的 `planning`（正在结合你的生活数据规划…）；
  - `status` 事件按文案归类为 `searching`（正在联网搜索…）/ `reading`（正在读取你的账本…）/ `planning` / `generating`；`delta` / `replace` 时进入 `generating`（正在生成…）；
  - 右侧「过程 N」按钮（key `ai-stage-toggle`）展开过程明细：服务端 `status.message` 原文、`meta`/`done` 的 `data_domains`（「已参考：…」）、`done.sources` 条数（「已检索到 N 条来源」）；明细只存在内存，不持久化。
- **消息操作行**（key `ai-msg-copy-$i` / `ai-msg-regenerate-$i` / `ai-msg-quote-$i` / `ai-msg-like-$i` / `ai-msg-dislike-$i`；仅在该条回复完成且正文非空后显示）：
  - 复制：复制当前可见正文（已剥离提案 JSON 与追问建议段）并提示「已复制消息内容」；
  - 重新生成：取该条回复之前最近的一条用户原文通过既有 `streamAiChat` 重发；
  - 引用到输入框：把正文（超过 600 字截断）转成 `> ` 引用块填入输入框并聚焦，可继续编辑追加；
  - 赞 / 踩：本地切换（再点一次取消），写入 `ai_message_feedback`（键格式见 `aiChatFeedbackKey`：会话 + 消息 id/内容摘要 + 序号，归一化为 `up` / `down`），选中态用主色/错误色图标标识；仅本地持久化，未落库（原因见 §5、§6）；
  - 保留原有「按原文重查」（`contextMode: 'fresh'`）按钮。
- **输入区重做**：`ChatComposer` 为胶囊形输入条 —— 左侧 `+` 附件按钮（key `ai-chat-attach`，沿用原 `_showImageSourceSheet`：拍照 / 从相册选择，上传与缩略图移除逻辑未改）、多行 `TextField`（key `ai-chat-input`，1–5 行自动增高、提示「发消息…」）、右侧语音按钮（key `ai-chat-voice`，见 §5）与发送/停止圆钮（发送 key `ai-chat-send`，空内容或上传中禁用；生成中变为停止 key `ai-chat-stop`，仍可中断当前流，行为与旧版一致）。
- **场景 chips**：输入框上方（非生成中且已有消息时显示）常驻 4 个：记一笔 / 本月花了多少 / 帮我排今天的待办 / 冰箱里有什么（key `ai-scene-chip-$i`）；点击把对应前缀/问句填入输入框并直接发送（「记一笔」发送「帮我记一笔：」后光标停在输入框可继续补全）。
- **追问建议（follow-ups）**：在回复正文下方显示 2–4 个 chips（key `ai-followup-$i-$j`），点击直接发送。优先读取 `done.followups` 结构化字段（数组字符串或 `{text|question|prompt|title}` 对象）；服务端当前尚未下发该字段，因此本地兜底从回复末尾的「你可以继续问：/你可能还想问：/追问建议：/猜你想问：/相关问题 / follow-up questions」等建议段提取（标题及列表从可见正文剥离，不重复渲染）。服务端落地 `followups` 后会自动优先使用，无需改前端。
- **历史会话面板**：由底部旧列表升级为 `ChatHistorySheet`（高度 72% 的 modal sheet，key `ai-history-sheet`）：
  - 搜索框（key `ai-history-search`，按标题实时过滤，不区分大小写；空结果提示「没有找到相关会话」）；
  - 置顶按钮（key `ai-history-pin-$id`）与「已置顶」标记；置顶会话排在列表最前，其余保持原顺序；
  - 重命名（菜单 → 对话框 → key `ai-history-rename-field` / `ai-history-rename-save`，空标题不提交）；
  - 删除确认对话框（「确定删除「标题」吗？删除后无法恢复。」，key `ai-history-delete-confirm`）；确认后调用已有 `ApiClient.deleteAiConversation(id)`（`DELETE /ai/conversations/{id}` 契约未变），本地同步移除会话；若删的是当前会话则回到空态；
  - 顶部「新对话」入口与「历史会话」标题；选择某条会话仍调用既有 `getAiConversation` 加载；
  - 面板内所有操作返回最新 `ChatHistorySnapshot` 就地刷新，不依赖重新拉列表的时序。
- **空内容 / 加载 / 报错**：`_loading && _messages.isEmpty` 的加载指示保留；流式失败或停止生成时的占位文案保留；提案确认卡、批量「全部确认（N）」、撤销、来源列表、数据域胶囊、图片消息与全屏预览全部保留原行为与 Key。

## 4. 偏好键与本地状态

| 偏好 | SharedPreferences 键 | 默认 | 说明 |
| --- | --- | --- | --- |
| 联网搜索 | `ai_web_search` | `true` | 影响 `streamAiChat(webSearch:)`；`initialQuery` 带 `freshQuery` 时仍强制开启 |
| 个人数据感知 | `ai_use_personal_data` | `true` | 影响 `streamAiChat(usePersonalData:)` |
| 文档模式 | `ai_chat_doc_mode` | `true` | `true` 文档流；`false` AI 气泡样式 |
| 赞 / 踩 | `ai_message_feedback` | `{}` | JSON Map<反馈键, `up`/`down`>；反馈键由 `aiChatFeedbackKey` 生成 |
| 会话重命名 | `ai_conv_local_titles` | `{}` | JSON Map<conversation_id, 标题>；仅本地覆盖显示，不写服务端 |
| 会话置顶 | `ai_conv_pinned` | `[]` | JSON List<conversation_id>，靠前优先 |

原 `ai_last_conv_id`、`ai_last_messages`、`ai_handled_actions` 本地缓存与已处理提案回执逻辑保持不变。

## 5. 接口契约与降级说明

- **未新增任何服务端调用**：`streamAiChat`、`streamAiPlan`、`listAiConversations`、`getAiConversation`、`deleteAiConversation`、图片上传、提案执行/撤销等全部沿用 `ApiClient` 现有方法与字段；`api_client.dart` 未改动。
- `streamAiChat` / `streamAiPlan` 的 SSE 事件处理保持原样：`meta`（conversation_id / data_domains）、`status`（message）、`delta`、`replace`、`done`（message_id / conversation_id / content / data_domains / sources / actions / quota）、`error`。仅在 `done` 时额外读取可选的 `followups` 字段（不存在则忽略）。
- 系统/设备返回的 `window_used` / `window_limit` 及其 `daily_used` / `daily_limit` 回退值仍按旧逻辑更新，仅展示条件改为 >80%。
- **后端缺失项的本地实现**：
  - 赞 / 踩落库：`server/src` 当前没有写消息反馈的接口（也无对应 `ai_messages.feedback` 路由），按任务约定“若无后端则本地”，只写本地 `ai_message_feedback`；
  - 会话重命名 / 置顶：服务端无对应接口，纯本地存储；
  - 删除：调用已有删除接口（唯一会改动服务端数据的会话操作），失败时面板弹出提示且不移除本地项；
  - follow-ups：服务端尚未产出结构化 `followups`，先用「服务端字段优先 + 本地尾部提取兜底」；
  - 语音：仅保留语音按钮与禁用式提示（点击 SnackBar「语音输入暂未开放，可以先用键盘输入或发图片」），未接任何语音识别；
  - 附件：`+` 仍只提供拍照 / 相册图片（与现有上传能力一致），未新增通用文件选择。

## 6. 未完成 / 已知限制

- **来源 / 数据域统一折叠**（§4.4 最后一项）：仍分别由 `_buildSourcesSection`（可折叠「来源（N）」）与 `_buildDataDomainsSection`（「已参考：…」胶囊）渲染，未合并为「参考了 N 个来源 · 读取了账本/待办」单行小字。
- **赞 / 踩未落库**：受限于服务端无接口，目前仅本地持久化；待后端提供反馈接口后在 `_toggleFeedback` 内补一次写请求即可。
- **follow-ups 非模型结构化产出**：服务端尚未返回 `followups`，当前依赖本地尾部提取兜底，不如模型结构化输出稳定；已预留 `done.followups` 兼容。
- **语音识别与通用文件附件**：未实现；语音按钮为提示型占位，附件仅图片。
- **智能滚动细节**：「用户有选中文本时不自动滚动」未实现；目前只依据是否在底部与滚动方向判断。距底阈值取 140px 而非方案文字中的 100px。
- **长按交互**：AI 正文长按仍为复制整条可见正文（提示「已复制消息内容」），完整操作入口为消息下方的操作行，未另做长按底部菜单。
- **真机截图未做**：本环境未连接真机/模拟器，未生成 `.tmp-shots/` 截图；仅完成 widget 测试与静态分析。
- **`chat_format.dart` 额外说明**：`aiChatPhaseFromStatus` 仅基于现有 `status.message` 文案归类，服务端若新增阶段文案可能需要补充映射。

## 7. 验证结果（真实运行）

环境：Windows，Flutter 3.50.3 / Dart 3.14.3（`--no-pub`，未安装任何依赖）。

| 命令（在 `app/` 下） | 结果 |
| --- | --- |
| `flutter test --no-pub test/chat_redesign_test.dart` | `00:06 +17: All tests passed!` |
| `flutter test --no-pub test/ai_chat_images_test.dart test/markdown_math_test.dart test/math_view_test.dart` | `00:01 +66: All tests passed!` |
| `flutter test --no-pub test/ai_assistant_test.dart test/ai_chat_images_test.dart test/markdown_math_test.dart test/math_view_test.dart test/chat_redesign_test.dart` | `00:07 +98: All tests passed!`（含 `chat_redesign_test.dart` 17 例，最终运行 18:42） |
| `flutter test --no-pub test/widget_test.dart` | `+1: All tests passed!`（4 个底栏页可渲染；18:42 运行） |
| `flutter analyze --no-pub lib/pages/ai_chat_page.dart lib/widgets/markdown_message_view.dart lib/widgets/chat lib/utils/chat_format.dart test/chat_redesign_test.dart` | 15 issues，**全部为 info，没有 warning / error**：10 条 `deprecated_member_use`（本环境 Flutter 3.50.3 提示 `package:flutter/material.dart` 已弃用、建议 `material_ui`；全应用及既有测试均使用 `flutter/material`，保持一致）+ 5 条 `curly_braces_in_flow_control_structures`（均落在 `ai_chat_page.dart` 既有代码行）。 |

> 说明：analyze 的 15 条 info 中，`curly_braces_in_flow_control_structures` 均落在 `ai_chat_page.dart` 的既有代码行（原 `_send` 的 `if (text == null) _inputCtrl.clear();` 与 `_confirmAllProposals` / `_undoBatch` 中的单行 if），为原文件既有风格提示，本次未改动这些受保护逻辑；`deprecated_member_use` 为 Flutter 3.50.3 对 `flutter/material` 的全局新提示，既有页面同样会触发。**无 warning、无 error。**

> 并发插曲（已解决，记录备查）：18:33:35–18:41 期间，并行趋势图任务（`reports`）新增的 `app/lib/widgets/trends/trend_charts.dart` 曾编译报错 `The argument type 'TextPainter' can't be assigned to the parameter type 'Paragraph'.`（`trend_charts.dart:57:24`），该文件被 `main.dart` 间接引入，导致 `ai_assistant_test.dart`、`widget_test.dart` 短暂在加载阶段失败。该文件不在聊天界面写入范围内，本次未改动；已同步给 `reports` 与 lead，由 `reports` 修复（18:41）后以上最终回归全部通过。

`chat_redesign_test.dart` 覆盖（17 例）：
1. `chat_format` 纯逻辑 4 例：额度阈值/文案与边界、阶段归类、追问拆分与服务端字段优先、历史排序过滤、反馈键与归一化；
2. 文档流与 Markdown 3 例：AI 无气泡 + 用户右对齐小气泡 + 操作行；fenced 代码块语言标签/复制（剪贴板真实捕获）/横向滚动/无语言回退；富文本综合：链接点击（测试宿主无 url_launcher → 超时后复制 URL 到剪贴板兜底）、`data:image` 内存图渲染、坏路径本地图失败占位不抛异常、三层嵌套列表缩进（4/22/40px）、任务列表 ☐/☑、引用块主色淡底与左侧竖线、表格横向滚动；
3. 空态与输入区 2 例：分组能力卡 + 示例 prompt 点击直接发送 + 进入对话后场景 chips 与点击发送；多行输入与空内容禁用发送；
4. 额度条 1 例：80% 不提示、超过 80% 才出现提醒；
5. 消息操作 2 例：复制、引用到输入框、赞/踩本地持久化与取消、重新生成走既有 stream；follow-ups 本地提取与服务端结构化字段；
6. 对话设置面板 2 例：联网搜索/个人数据偏好移入菜单并影响下一次请求；文档模式默认开启、切气泡并持久化；
7. 历史会话面板 1 例：本地搜索、置顶排序、重命名持久化、删除确认调用既有 `deleteAiConversation`（且不触发新建接口）；
8. 流式输出与智能滚动 1 例：阶段状态条可展开 → 流式光标 → 用户上滑后自动滚动不再抢滚动并出现「回到底部」提示 → 点按恢复跟随并贴底。

既有 AI 回归测试全部通过：`ai_assistant_test.dart`、`ai_chat_images_test.dart`、`markdown_math_test.dart`、`math_view_test.dart`、`chat_redesign_test.dart` 合并 98 例全绿；`widget_test.dart` 1 例通过。
