# ai-app：App 端 v1.8 AI 体验前端（T17 / Batch 4）

范围：总方案 §3.1（语音输入、可编辑提案卡）、§7 Batch 4（管理员 LLM 路由面板）；契约 `docs/v18/CONTRACT.md` §2/§3。
本文件列出新增/改动文件、控件 Key、接线 patch-request、测试结果与降级点。

## 1. 新增 / 改动文件

| 文件 | 类型 | 说明 |
| --- | --- | --- |
| `app/lib/services/voice_input_service.dart` | 新增 | `VoiceInputService`：封装 `speech_to_text`（经 `SpeechEngine` 抽象注入 fake），状态码降级，不抛未捕获异常 |
| `app/lib/widgets/ai/voice_input_button.dart` | 新增 | `VoiceInputButton`：麦克风按钮、录音中脉动指示、SnackBar 降级、Semantics；听写文本写入传入的 `TextEditingController` |
| `app/lib/widgets/ai/proposal_edit_card.dart` | 新增 | `ProposalEditCard`：AI 回复气泡内的可编辑提案卡（金额/分类/日期/备注/标题），校验、提交 loading 防重、失败保留重试、成功回执、撤销入口 |
| `app/lib/widgets/chat/chat_composer.dart` | 修改（纯增量） | 新增可选构造参数 `Widget? voiceButton`；传入时替换输入栏右侧默认麦克风占位按钮；不传保持旧行为（`ai-chat-voice` 占位按钮 + `onVoice` 提示） |
| `app/lib/pages/llm_admin_page.dart` | 新增 | `LlmAdminApi` + `LlmAdminPage`：管理员 LLM 用途路由/候选模型/预算配额视图，编辑保存、连通性测试，非管理员无权限态 |
| `app/test/ai_chat_v18_test.dart` | 新增 | 语音服务/语音按钮/ChatComposer/提案卡 26 个测试 |
| `app/test/llm_admin_v18_test.dart` | 新增 | LLM 管理页 12 个测试（MockClient fake 服务端） |
| `docs/v18/ai-app.md` | 新增 | 本文件 |
| `docs/v18/patch-requests/ai-app.md` | 新增 | 接线请求（`main.dart` 入口；`ai_chat_page.dart` 语音按钮 + 提案卡）；**未改** `ai_chat_page.dart`/`main.dart`/`profile_page.dart`/`ai_assistant_settings_page.dart`/`app_state.dart`/`pubspec.yaml` |

未新增 pubspec 依赖：`speech_to_text`、`http` 均已在 `pubspec.yaml`。未接入 `record`/`flutter_sound`，
语音输入**仅做 speech_to_text 实时听写**（不产生录音文件）。

## 2. API 摘要

### 2.1 `VoiceInputService`（`services/voice_input_service.dart`）

```dart
enum VoiceInputStatus {
  ready, listening,
  permissionDenied, unavailable, unsupported, busy, error, disposed,
}
extension VoiceInputStatusX on VoiceInputStatus {
  bool get isListening; bool get isFailure;
  String get userMessage; // 中文提示，供 SnackBar
}
class VoiceInputException implements Exception { final VoiceInputStatus status; final String message; }
abstract class SpeechEngine { isSupported/isAvailable/isListening; initialize({onError,onStatus}); hasPermission(); listen({onResult,localeId,listenFor,pauseFor}); stop(); cancel(); }
class SpeechToTextEngine implements SpeechEngine { /* 包装 package:speech_to_text 的 SpeechToText 单例 */ }
class VoiceInputService {
  VoiceInputService({SpeechEngine? engine, bool? platformSupported});
  Future<VoiceInputStatus> initialize();
  Future<VoiceInputStatus> start({
    ValueChanged<String>? onPartial, ValueChanged<String>? onFinal,
    ValueChanged<VoiceInputStatus>? onStateChange,
    String? localeId, Duration listenFor = const Duration(seconds: 30),
    Duration pauseFor = const Duration(seconds: 3),
  });
  Future<void> stop();
  Future<void> cancel();
  Future<void> dispose();
  VoiceInputStatus get status; bool get isListening; bool get isAvailable;
}
VoiceInputStatus voiceInputStatusFromSpeechError(String errorMsg);
```

- 降级映射（`voiceInputStatusFromSpeechError`）：`permission`/`not_allowed`/`denied` ⇒ `permissionDenied`；
  `unsupport` ⇒ `unsupported`；`unavailable`/`not_available`/`no_engine`/`language`/`network`/`server`/`service` ⇒ `unavailable`；
  其余 ⇒ `error`。非 Android/iOS/macOS/web 的平台默认 `unsupported`（可注入 `platformSupported` 覆盖）。
- 语音识别回调：`onPartial` 仅增量片段；`onFinal` 只给最终文本（`SpeechRecognitionResult.isFinal` 或 `finalResult: true`）；
  识别错误（引擎 `onError`）与状态 `done`/`notListening` 时自动结束并复位 `status`（保持可用）。
- 权限：`initialize()` 前不请求权限；`hasPermission()` 在平台不支持/插件不可访问时返回 false/异常 → 映射为对应状态码，不抛出；
  `start()` 在权限被拒、引擎不可用、已 disposed 时返回对应状态码且不进入 listening；重复 `start()` 返回 `busy`。
  `stop()`/`cancel()`/`dispose()` 的底层异常一律吞掉并复位状态。
- `isAvailable`：平台支持且引擎可用；未 `initialize()` 时也做一次轻量检查（结果缓存）。

### 2.2 `VoiceInputButton`（`widgets/ai/voice_input_button.dart`）

```dart
VoiceInputButton({
  Key? key = const ValueKey('ai-chat-voice'),
  VoiceInputService? service,          // 缺省自建并自释放；外部注入时只 stop/cancel 不 dispose
  TextEditingController? controller,   // 听写文本写入目标（追加在已有文本之后）
  ValueChanged<String>? onPartial, ValueChanged<String>? onFinal,
  ValueChanged<bool>? onListeningChanged,
  String? localeId, bool enabled = true,
  double iconSize = 23,
  Duration? listenFor, Duration? pauseFor,
})
```

- 空闲：`Icons.mic_none_rounded`，tooltip/Semantics 「语音输入」；点按 → `initialize()` + `start()`。
- 录音中：`Icons.mic`（主题色）+ 脉动外圈（`AnimationController` 850ms 往返，缩放 1.0↔1.35 + 透明度渐变），
  `Key('voice_input_pulse')` 仅录音中存在；Semantics `label: '停止语音输入'`、`toggled: true`、`button: true`、
  `hint: '点按结束语音输入'`；再次点按 `stop()`。
- 听写文本：开始时记录 `baseText = controller.text`，partial 时写 `baseText + partial`，final 时写 `baseText + final`；
  结束时保持最终文本（`cancel()` 仅在 dispose 时调用）。
- 降级：权限拒绝/引擎不可用/平台不支持/识别错误 → `ScaffoldMessenger.of(context).showSnackBar(...)`（文案取
  `status.userMessage`，如「没有麦克风权限，请在系统设置中允许访问麦克风；也可以继续用键盘输入」），按钮回到空闲态；
  不抛异常、不阻塞 `TextEditingController`，键盘可继续输入。
- 状态变化通过 `onListeningChanged(bool)` 回传宿主（可选）。

### 2.3 `ProposalEditCard`（`widgets/ai/proposal_edit_card.dart`）

```dart
typedef ProposalSubmitCallback = Future<void> Function(Map<String, dynamic> edited);
typedef ProposalUndoCallback = Future<void> Function();

ProposalEditCard({
  required Map<String, dynamic> action,  // 提案 action（如 {'type':'transaction','amount':12.5,'category':'餐饮','occurred_at':'2026-12-20','note':'午饭','tx_type':'expense'}）
  String? proposalId, String? status, String? resultId,  // 服务端回执态：null/proposed 可编辑；committed/undone 只读回执
  ProposalSubmitCallback? onSubmit,      // 必传（待处理态）；抛异常 → 卡片展示失败并保留编辑值
  ProposalUndoCallback? onUndo,          // 仅 committed 且 onUndo != null 时展示「撤销」
});
```

- 字段**按 `action` 实际包含的键渲染**（`type` 只决定标题/图标与摘要格式），无对应键则不渲染该输入框：
  - 金额：action 含 `amount` → 编辑 `amount`（元，`double`；初始显示 `toStringAsFixed(2)`）；若**不含** `amount` 但含
    `expected_amount_cents` → 输入框按元显示（分 ÷ 100），提交回写 `expected_amount_cents`（`int` 分）；两者同时存在时只编辑/回写 `amount`，
    `expected_amount_cents` 原样保留。输入框 Key `proposal_edit_amount`、`keyboardType: numberWithOptions(decimal: true)`。
  - 分类 `category`（Key `proposal_edit_category`）、日期 `occurred_at`（Key `proposal_edit_occurred_at`，带日历按钮）、
    标题 `title`（Key `proposal_edit_title`）、截止日期 `due_date`（Key `proposal_edit_due_date`，带日历按钮）、备注 `note`（Key `proposal_edit_note`）。
  - `transaction` 典型 action：`amount`/`category`/`occurred_at`/`note`/`tx_type`；`todo`：`title`/`due_date`。其它 type：按存在的键只读/可编辑 + 提交按钮。
- 校验（`validateProposalAmountInput` / `validateProposalDateInput`）：
  - 金额：去首尾空格后须匹配 `^\d+(\.\d{1,2})?$`、`> 0` 且 `<= 999999999.99`（不接受负号、`¥`、千分位、三位以上小数）。
    错误文案：空 →「请填写金额」；`-5` →「金额必须大于 0」；`12.345` →「金额最多保留两位小数」；`abc` →「请输入有效金额（数字，最多两位小数）」；
    `0`/`0.00` →「金额必须大于 0」。错误同时显示在 `TextFormField.errorText` 与卡内 `proposal_edit_error`；校验失败不发请求。
  - 日期：空则 `occurred_at` 输出 `''`、`due_date` 移除该键（`due_date` 可空）；非空须为 `YYYY-MM-DD` 且是真实日历日期（1900–2100）；
    格式错 →「日期格式应为 YYYY-MM-DD」，不存在的日期 →「日期无效」。标题（todo）非空。
- 规范化：`normalizeProposalAmount(text)` = `double.parse(text.trim()).toStringAsFixed(2)`（`12`→`12.00`、`12.5`→`12.50`）；
  校验通过后提交时、以及失焦（`FocusNode` listener）时把输入框文本规范为两位小数；**提交 payload 与界面显示一致**：
  `amount: 88.5`（界面 `88.50`）、`category: '交通'`、`occurred_at: '2026-12-20'`、`note: '打车回家'`；分类/标题/日期去首尾空格并回写输入框；
  `note`/`due_date` 为空时从 payload 移除该键；其余未知键（`tx_type`、`type` 等）原样保留；payload 为编辑后的完整 action。
- 提交：`_submitting` 时输入框与按钮禁用，按钮显示「提交中…」（`CircularProgressIndicator` + 文案；`_submit()` 入口有 `_submitting || _handled` 防重）；
  `onSubmit(edited)` 正常返回后本地置 `_committed = true` 并显示回执（`Key('proposal_edit_receipt')`）：
  若传入的 `resultId` 非空 →「已提交 · 回执 #<resultId>」，否则「已提交 · 回执已生成」；`proposal_edit_summary` 显示提交后摘要
  （`_receiptSummary`：收支/`¥金额`/分类/日期/标题/截止/备注，与 payload 一致）。
  失败（`onSubmit` 抛错）→ `_submitError = '提交失败：<describeProposalError(e)>'`（`proposal_edit_error`），保留所有输入值不动，
  按钮恢复可点、文案变「重试提交」，可再次提交；期间不显示成功回执。校验失败 → 不发请求、`onSubmit` 不被调用。
- 撤销：回执态下 `_committed && !_undone && onUndo != null` 时显示 `TextButton.icon`（`Key('proposal_edit_undo')`，「撤销」）；
  执行中按钮禁用并显示「撤销中…」防重；成功 → `_undone = true`，回执文案变「已撤销 · 回执已保留」且撤销按钮消失；
  失败 → `proposal_edit_undo_error`「撤销失败：<…>」，保持 committed 回执态与撤销按钮可重试。
- 状态同步（`didUpdateWidget`）：父级把 `status` 改为 `committed`/`undone` 时置 `_committed = true`（`undone` 时 `_undone = true`），
  回执摘要优先用本地 `_submittedPayload`，否则退回 `widget.action`；`status` 无变化时不重置本地编辑态。

### 2.4 `LlmAdminApi` / `LlmAdminPage`（`pages/llm_admin_page.dart`）

服务端真实端点（`server/src/routes/llm-admin.ts`，挂载 `/api/admin/llm`，仅管理员；非管理员 403）：

| 方法与路径 | 用途 | 请求体 | 响应 |
| --- | --- | --- | --- |
| `GET /api/admin/llm/overview` | 路由/模型/预算总览 | — | `{overview: {routes, profiles, features, gray, shadow, audit, persistence, fallback_order, ...}}`（解包 `overview`；也兼容裸对象） |
| `PUT /api/admin/llm/routes` | 保存用途路由 | `{routes: {<feature>: <profileId \| null>}}` | `{overview: {...}}`（解包） |
| `POST /api/admin/llm/probe` | 测试候选模型连通性（不传参数 = 全部候选） | `{}`，可选 `{"profile_id": "<id>"}`、`{"timeout_ms": <int>}` | `{results: [{model?, profile_id?, reachable: bool, latency_ms?: num, error?: string}], overview?: {...}}`（服务端 `GET /api/admin/llm/overview` 另含 `profiles`/`features`/`gray`/`shadow`/`audit`/`persistence`/`fallback_order` 等） |

```dart
class LlmAdminApi {
  LlmAdminApi({required String baseUrl, required String apiKey, http.Client? httpClient,
               Duration timeout = const Duration(seconds: 20), Duration probeTimeout = const Duration(seconds: 45)});
  Future<Map<String, dynamic>> fetchOverview();                 // GET  → 解包 res['overview']（裸对象兼容）
  Future<Map<String, dynamic>> saveRoutes(Map<String, String?> routes); // PUT body {'routes': routes} → 原始响应（含 overview）
  Future<Map<String, dynamic>> probe({int? timeoutMs, String? profileId}); // POST body {'timeout_ms'?, 'profile_id'?} → 原始响应
  void close();                                                 // 仅关闭自建 http.Client
}
```

- 请求头：`Content-Type: application/json`、`Accept: application/json`、`X-API-Key: <apiKey>`（与 `api_client.dart` 一致，由服务端鉴权；空 key 不发送）。
  超时：普通请求 20s、探测 45s。
- 错误处理：非 2xx → `apiExceptionFromResponse(statusCode, payload)` 抛 `ApiException`（空/非 JSON 响应体包装为 `{error: 'http_<code>', message: ...}`）；
  2xx 但响应体不是合法 JSON → `ApiException(statusCode, '服务端返回了无法解析的响应')`；
  页面 `_friendlyError` 将 `ApiException` 格式化为「message（HTTP code）」（403 →「无权限（403）」，401 →「未登录或 API Key 无效（401）」），
  `TimeoutException` →「请求超时，请检查服务器网络后重试」，其余异常取 `e.toString()` 去掉 `Exception: ` 前缀。403 在加载/保存时直接切到无权限态。
- 页面构造：`LlmAdminPage({AppState? state, String? baseUrl, String? apiKey, http.Client? httpClient, bool? isAdmin, LlmAdminApi? api})`；
  生产传 `LlmAdminPage(state: _state)`（用 `state.serverUrl`/`state.apiKey`/`state.isAdmin`）；测试可注入 `baseUrl`/`apiKey`/`httpClient`/`isAdmin` 或 `api`。
  权限在 `initState` 判定：`_admin = widget.isAdmin ?? widget.state?.isAdmin ?? true`；为 false 时直接进入无权限态、不发请求。
- 布局（`Scaffold`：AppBar「LLM 路由管理」+ 操作区 `IconButton` 刷新 `llm_admin_refresh`；body 为 `ListView` `Key('llm_admin_list')`；
  底部 `bottomNavigationBar` 操作栏）：
  1. 状态横幅 `Key('llm_admin_status')`（信息/成功/错误三色 + 图标；显示加载、保存、探测结果与错误；文案如下）；
  2. **用途路由**（分区标题「用途路由」）：`_routes` 的每个 feature 一行 `InputDecorator(labelText: 中文名 + feature, helperText: 已修改：旧 → 新（保存后生效）/ 用途 <feature>）`，
     内部 `DropdownButton<String>` `Key('llm_admin_route_<feature>')`；选项：`自动（未指定，按回退链选择）`（值 `''`，保存时发 `null`）、
     所有候选档案「`<id> · <model>`」+ 后缀「（已禁用）」/「（未配置 Key）」、以及当选值不在候选中时的「`<selected>（当前配置，不在候选列表）`」；
     保存/测试/加载中禁用下拉。空 → `llm_admin_empty_routes`「服务端未返回任何用途路由配置」。
  3. **候选模型**（标题「候选模型」+「共 N 个档案（来自服务端 registry / 环境变量，只读）」）：`Key('llm_admin_profile_<id>')` 卡片：
     标题「`<id> · <model>`」、徽标「旧环境变量」「可用」/「未配置 Key」（`configured == false`）/「已禁用」（`enabled == false`）、
     `base_url`、`Key：<key_masked>`、`capabilities` chips（工具/视觉/JSON/流式/上下文 N）、以及服务端 overview 携带的最近探测结果
     `profile.probe`（「最近探测：可达 · Xms」/「最近探测：失败 · err」）。候选模型为只读展示，无单独探测按钮。
     空 → `llm_admin_empty_profiles`「暂无候选模型，请先在服务端配置 LLM_PROFILES 或环境变量」。
  4. **预算 / 配额**（仅当 overview 含 `quota`/`budget`/`limits` 时展示，分区标题「预算 / 配额」）：逐项显示 `key：value`（map 显示 `k=v，…`，list 逗号连接）；
     overview 含 `audit` map 时再显示「用量与审计」：「审计缓冲 N 条 · 审计表 <table>」等。
  5. **最近一次连通性测试**（仅探测返回 `results` 后出现）：标题副文案「x/y 可达 · 平均延迟 Xms · 客户端耗时 Yms」；
     每条结果一行 `Key('llm_admin_probe_<profile_id>')`：可达 →「`<id>（<model>） · 可达 · <latency_ms>ms`」，失败 →「`<id> · 失败：<error>`」。
  6. **运行信息（只读）** `Key('llm_admin_extras')`：配置版本/更新时间（`version`/`updated_at`）、持久化（`persistence.enabled/loaded_from_store/store_table/last_save_ok`）、
     回退顺序（`fallback_order`）、已禁用档案（`disabled_profiles`）、灰度（`gray` 每 feature → profile percent%）、影子（`shadow` 每 feature → profile）；全空则不渲染。
- 底部操作栏（`_forbidden` 或首屏加载失败时不渲染）：`Key('llm_admin_save')` `FilledButton.icon`「保存路由」/「保存路由（有未保存修改）」/「保存中…」
  （无改动、加载/保存/测试中、`_overview == null` 均禁用）；`Key('llm_admin_test')` `OutlinedButton.icon`「测试连接」/「测试中…」（加载/保存/测试中或 `_overview == null` 禁用）。
  保存只提交有变更的 feature（`''` → `null`）；成功：若响应带 `overview` 则以之刷新（否则保留本地草稿）并重置原始路由 → 状态「保存成功：已更新 N 项路由」+ SnackBar「路由已保存」；
  失败（非 403）：保留用户已选路由（草稿不回滚）→ 状态「保存失败：<friendly>」+ 红色错误语义，可直接重试；403 → 切无权限态。
- 连通性测试（`_probe`）：`onPressed` 时若正在保存/测试或 `_overview == null` 则忽略；状态「正在测试连通性…」；调用 `POST /probe`（`profileId` 参数仅存在于 `LlmAdminApi.probe`，页面按钮不带参 = 全部候选）：
  - 成功指示按 `result['reachable'] == true` 计数、延迟取 `result['latency_ms']`；
  - 全部可达：状态「连接正常：N 个可达[，M 个失败] · 平均延迟 Xms · 耗时 Yms」（ok 语义）；
  - 全部不可达：「连接失败：全部 N 个模型不可达（<首个非空 error>） · 耗时 Yms」（error 语义）；
  - `results` 为空：「连通性测试完成，但服务端未返回任何模型配置 · 耗时 Yms」（info 语义）；
  - 请求异常/HTTP 错误：「连接测试失败：<friendly>」，清空结果行，保留已加载的配置；响应带 `overview` 时只更新档案展示，不覆盖未保存的路由草稿。
- 状态：首次加载中 `llm_admin_loading`（仅 `CircularProgressIndicator`）；加载失败 `llm_admin_error`（服务端 message）+「重试」`llm_admin_retry`；
  刷新中（已有 overview 时）保留内容，状态横幅显示「正在加载…」；非管理员（本地判定）或服务端 403 → `llm_admin_forbidden`
  「仅管理员可访问」+「当前账号没有管理 LLM 路由的权限，请联系家庭管理员。」，不展示任何管理数据与底部操作栏（刷新按钮也隐藏）。

## 3. 稳定 Key 清单

| 控件 | Key |
| --- | --- |
| 语音按钮（`ChatComposer` 默认占位 & `VoiceInputButton` 默认） | `ValueKey('ai-chat-voice')` |
| 语音按钮录音中脉动外圈（仅录音中存在） | `ValueKey('voice_input_pulse')` |
| 语音按钮图标 | `ValueKey('voice_input_button_icon')` |
| 提案卡金额输入框 | `ValueKey('proposal_edit_amount')` |
| 提案卡分类输入框 | `ValueKey('proposal_edit_category')` |
| 提案卡日期 / 备注 / 标题 / 截止日期 | `ValueKey('proposal_edit_occurred_at')` / `proposal_edit_note` / `proposal_edit_title` / `proposal_edit_due_date` |
| 提案卡提交按钮 | `ValueKey('proposal_edit_submit')` |
| 提案卡错误 / 回执 / 摘要 / 撤销 / 撤销错误 | `ValueKey('proposal_edit_error')` / `proposal_edit_receipt` / `proposal_edit_summary` / `proposal_edit_undo` / `proposal_edit_undo_error` |
| 提案卡根容器 | `ValueKey('proposal_edit_card_<proposalId 或 type>')` |
| LLM 路由管理：用途路由下拉 | `ValueKey('llm_admin_route_<feature>')`（如 `llm_admin_route_chat`、`llm_admin_route_cheap`、`llm_admin_route_vision`、`llm_admin_route_embedding`） |
| LLM 管理：保存 / 测试连接 / 状态横幅 | `ValueKey('llm_admin_save')` / `ValueKey('llm_admin_test')` / `ValueKey('llm_admin_status')` |
| LLM 管理：加载 / 错误 / 重试 / 刷新 / 无权限 | `llm_admin_loading` / `llm_admin_error` / `llm_admin_retry` / `llm_admin_refresh` / `llm_admin_forbidden` |
| LLM 管理：候选模型卡片 / 探测结果行（「最近一次连通性测试」中每个 profile 一行，不是按钮） | `llm_admin_profile_<id>` / `llm_admin_probe_<id>` |
| LLM 管理：空态 | `llm_admin_empty_routes` / `llm_admin_empty_profiles` |
| LLM 管理：列表 / 扩展信息 | `llm_admin_list` / `llm_admin_extras`（预算配额区无独立 Key，见 `llm_admin_extras` 之前的分区） |
| 提案卡：日期选择按钮 | `proposal_edit_occurred_at_pick` / `proposal_edit_due_date_pick` |

## 4. Patch-requests（见 `docs/v18/patch-requests/ai-app.md`）

| # | 目标文件 | 内容 | 必需 |
| --- | --- | --- | --- |
| P1 | `app/lib/main.dart`（import 行 7 后；行 178 `ProfilePage(state: _state),`，2026-12-20 23:28 复核） | 传 `onOpenLlmAdmin` → `Navigator.push(LlmAdminPage(state: _state))` | 是（入口） |
| P2 | `app/lib/pages/ai_chat_page.dart`（import 行 22 后；`_buildComposer()` 行 2825 `onAttach:` 前） | import `voice_input_button.dart`；`ChatComposer(...)` 加 `voiceButton: VoiceInputButton(controller: _inputCtrl),` | 是（语音入口） |
| P3 | `app/lib/pages/ai_chat_page.dart`（行 2025 前插 helper；行 2047 后插早分支） | import `proposal_edit_card.dart`；新增 `_commitEditedProposal` / `_undoEditedProposal`；`_buildActionConfirmCard` 对 `transaction`/`todo` 返回 `ProposalEditCard` | 是（提案卡入口） |
| P4 | `profile_page.dart` / `ai_assistant_settings_page.dart` | 无需改动（`onOpenLlmAdmin` 已就绪，只差 P1 传参） | — |
| P5 | 对话页直达 LLM 管理 | 可选，不阻塞 | 否 |

## 5. 测试与验证结果（2026-12-20 23:21–23:22，Flutter 3.50 / `--no-pub`）

- `flutter analyze --no-pub lib/services/voice_input_service.dart lib/widgets/ai lib/pages/llm_admin_page.dart lib/widgets/chat/chat_composer.dart test/ai_chat_v18_test.dart test/llm_admin_v18_test.dart`
  → **0 error / 0 warning**；仅 6 条 `deprecated_member_use` info，均为 `package:flutter/material.dart`（Flutter 3.50 仓库级 info，`chat_composer.dart` 原有）。
- `flutter test --no-pub test/ai_chat_v18_test.dart` → **26 passed**。
- `flutter test --no-pub test/llm_admin_v18_test.dart` → **12 passed**。
- 两文件合跑 → **38 passed**（`+38: All tests passed!`）。
- 回归（既有测试）：
  `flutter test --no-pub test/ai_chat_v17_test.dart test/ai_chat_scroll_test.dart test/ai_chat_images_test.dart test/ai_chat_drawer_v18_test.dart test/ai_assistant_test.dart test/chat_redesign_test.dart`
  → **72 passed**（`+72: All tests passed!`，exit 0）。其中 `chat_redesign_test.dart` 校验旧 `ChatComposer` 默认语音按钮行为未回归。

### `test/ai_chat_v18_test.dart` 覆盖（26 = 9 test + 17 testWidgets）

- `VoiceInputService`（fake `SpeechEngine` 注入，9 个 `test`）：
  `initialize` → `ready`，`start` 后 partial/final 回调与状态流转正确、final 后复位；
  final 为空时回退到最后一次 partial，纯空白 partial 被忽略；
  权限拒绝（`initialize` 返回 false 且 `hasPermission=false`；`initialize` 以 `error_permission` 回调返回 false）→ `permissionDenied`，不进入听写、不抛异常；
  引擎不可用（`initialize` false 但有权限）→ `unavailable` 且 `isAvailable=false`；
  平台不支持（Linux / 插件未注册）→ `unsupported`，且不调用引擎 `initialize`；
  平台异常（`PlatformException` / `MissingPluginException`）被捕获为状态码，绝不外抛；
  听写中权限被撤销 / 识别服务异常：通过 `onStateChange` 上报并复位；
  `start` 重入返回 `busy`；`stop` 转发引擎并保留 final；`cancel` 丢弃迟到结果；`dispose` 幂等；`userMessage` 文案（如 `unsupported` 含「暂不支持语音输入」）。
- `VoiceInputButton` + `ChatComposer`（7 个 `testWidgets`）：
  点按开始听写 → `voice_input_pulse` 出现（录音脉动指示）、Semantics label「停止语音输入」/ `toggled: true`、partial/final 写入输入框并保留已有文字；
  权限拒绝 → 弹 SnackBar 明确提示、不进入录音态（无 `voice_input_pulse`）、输入框仍可继续打字；
  引擎不可用 → SnackBar 提示改用键盘输入、不抛异常；
  听写中权限被撤销 → 结束脉动并弹 SnackBar 降级提示；
  `VoiceInputButton` 未注入 `service` 时自建并释放；外部 `service` 不在按钮 dispose 时被销毁；
  `ChatComposer` 默认行为不回归：无 `voiceButton` 时仍走 `onVoice` 回调（旧测试语义）；
  `ChatComposer` 带 `VoiceInputButton` 插槽：听写实时填入输入框，仍可打字与发送。
- `ProposalEditCard`（1 个纯函数 `test` + 9 个 `testWidgets`）：
  金额/分类/备注校验纯函数（`0`/`0.00`/`-3` →「金额必须大于 0」、`12.345` →「金额最多保留两位小数」、`abc` →「请输入有效金额（数字，最多两位小数）」、空 →「请填写金额」、`2026-2-3` →「日期格式应为 YYYY-MM-DD」等）；
  改金额/分类/备注后提交：提交中字段仍显示规范化的 `88.50`（与 payload 金额 `88.5` 一致），payload 的金额/分类/备注与界面显示一致并保留原 `type/tx_type`；成功回执「已提交 · 回执已生成」，摘要来自实际提交的 payload；
  非法金额（`0` / `0.00` / `-5` / `12.345` / `abc` / 空）被校验拦截（行内错误），不调用 `onSubmit`、不篡改输入；
  分类为空（「请填写分类」）/ 日期非法被拦截；
  提交中 loading 防重（按钮禁用、重复点按只提交一次）；失败显示「提交失败：…」、保留编辑值、按钮变「重试提交」，重试成功后显示「已提交 · 回执已生成」；
  已提交状态展示服务端回执 `已提交 · 回执 #act_42`；撤销失败可重试（保留回执），撤销成功显示「已撤销 · 回执已保留」；
  `undone` 初始只读显示「已撤销 · 回执已保留」；无 `onUndo` 时不显示撤销入口；
  待办提案：标题必填（「请填写标题」）、截止日期格式校验且可留空、备注可清空、payload 保留原类型；
  报销提案：以元编辑、按分提交（`expected_amount_cents: 20050`）、显示两位小数；
  无 `onSubmit` 时只读展示（有字段但无提交按钮）；未知类型无字段也可展示。

### `test/llm_admin_v18_test.dart` 覆盖（12 个 `testWidgets`，MockClient fake 服务端）

- 加载与展示（4）：
  加载：`GET /api/admin/llm/overview`，请求头带 `X-API-Key: test-key`；四个下拉 `llm_admin_route_chat/cheap/vision/embedding` 初值为 `main/cheap/vision/""`（`null` → 自动/未指定）；
  状态含「已加载 4 条用途路由」「5 个候选模型」；候选卡片 `llm_admin_profile_<id>`（`main`/`cheap`/`vision`/`offline`/`keyless`，徽标「旧环境变量」「已禁用」「未配置 Key」，能力「工具」「视觉」「上下文 128000」，`sk-***1234`）；
  运行信息 `llm_admin_extras`（配置版本、持久化、回退顺序、灰度、影子、审计缓冲 3 条）；未修改时保存按钮禁用。
  服务端返回 `budget` map 时展示「预算 / 配额」区块（`daily_tokens：200000`、`daily_used：12000`、`reset_at：04:00`）。
  空态：`llm_admin_empty_routes` +「服务端未返回任何用途路由配置」、`llm_admin_empty_profiles` +「暂无候选模型，请先在服务端配置 LLM_PROFILES 或环境变量」、状态含「已加载 0 条用途路由」、保存按钮禁用。
  加载失败（HTTP 500 JSON error）：`llm_admin_error` 含服务端 message「服务暂时不可用」与「HTTP 500」、`llm_admin_retry` 存在、不渲染路由与底部保存/测试栏；点重试后再次 GET 并展示配置与操作栏。
- 编辑与保存（3）：
  修改 chat 为 `cheap · qwen-turbo` → 辅助文案「已修改：main → cheap」、保存按钮启用 → 点 `llm_admin_save` → `PUT /api/admin/llm/routes`（带 `X-API-Key`）body 仅 `{"routes": {"chat": "cheap"}}` → 状态含「保存成功」「1 项路由」、草稿对齐、保存按钮禁用、SnackBar「路由已保存」。
  选「自动（未指定，按回退链选择）」+ 同时改 vision → PUT body `{"routes": {"chat": null, "vision": "main"}}`，保存后下拉值保持。
  保存失败（HTTP 500）：状态含「保存失败」「写入失败」「HTTP 500」，草稿保留 `cheap` 与「已修改：main → cheap」、保存按钮仍可用、无成功 SnackBar；再次点保存重试成功。
- 连通性测试（3）：
  点 `llm_admin_test` → `POST /api/admin/llm/probe` body `{}`；全部可达 → 状态含「连接正常」「2 个可达」「平均延迟 120ms」「耗时 …ms」；出现「最近一次连通性测试」「2/2 可达」与探测结果行 `llm_admin_probe_main` / `llm_admin_probe_cheap`（「main（gpt-4o-mini） · 可达 · 180ms」等）；测试不改变未保存草稿/保存按钮状态。
  全部不可达 → 状态含「连接失败」「2 个模型不可达」「timeout_after_10000ms」「耗时」且不含「连接正常」；结果行「main · 失败：timeout_after_10000ms」「cheap · 失败：auth_failed」、「0/2 可达」。
  探测请求本身失败（HTTP 500）→ 状态含「连接测试失败」「探测服务异常」「HTTP 500」，不破坏已加载的路由/候选模型、不显示探测结果行；服务恢复后再次点 `llm_admin_test` 成功（`probeCalls == 2`，出现 `llm_admin_probe_main`）。
- 权限（2）：
  `isAdmin: false` → `llm_admin_forbidden`「仅管理员可访问」「当前账号没有管理 LLM 路由的权限，请联系家庭管理员。」，不发起任何请求（`server.requests` 为空），不渲染路由/保存/测试/刷新。
  服务端返回 403 → 同样无权限态，不渲染状态横幅与任何管理数据。

> 说明：`LlmAdminPage` 的探测结果行 `llm_admin_probe_<id>` 是「最近一次连通性测试」中的只读结果展示；批量探测按钮是 `llm_admin_test`（`LlmAdminApi.probe(profileId: ...)` 的按档案探测能力保留在 service 层，页面未单独暴露按钮）。

## 6. 降级点与已知限制

1. **语音仅实时听写**：未集成 `record`/`flutter_sound`（pubspec 未加依赖），不保存音频文件；识别最终文本以引擎 final 为准，静默超时 `pauseFor=3s`、单次最长 `listenFor=30s`。
2. **平台不支持**（桌面/Web 未启用插件）：`VoiceInputService.start` 返回 `unsupported`，按钮弹出「当前平台不支持语音输入，请直接用键盘输入或发图片」SnackBar，输入框不受影响；`ChatComposer` 不传 `voiceButton` 的旧页面仍显示原占位提示。
3. **权限被拒 / 引擎不可用 / 识别错误**：全部映射为状态码 + 中文提示，不抛未捕获异常；无权限时不会自动跳系统设置页（需用户手动授权后重试）。
4. **听写中页面销毁**：`VoiceInputButton.dispose` 调 `cancel()` 并释放自建 service 与动画控制器；外部注入的 service 生命周期归调用方。
5. **提案提交失败/超时**：异常交由卡片展示并保留编辑值；重试幂等由服务端 `proposal_id` 回执保证；卡片不改 `app_state`，成功/撤销后的本地回执、缓存与 `syncAll` 由宿主回调（patch-request P3）负责。
6. **提案卡覆盖范围**：仅 `transaction` / `todo` 接入可编辑卡（patch P3 早分支）；`wishlist`/`shopping`/`pantry`/`recipe` 仍走旧确认卡，避免改动尚未支持编辑的字段。
7. **LLM 管理页**：依赖服务端 `/api/admin/llm/*` 仅管理员可访问；非管理员（本地 `isAdmin=false`，或加载/保存/探测任一步服务端返回 403）只显示无权限态；网络错误/超时由 `_friendlyError` 转为中文提示（`TimeoutException` →「请求超时，请检查服务器网络后重试」，`ApiException` →「message（HTTP code）」，其余异常去掉 `Exception: ` 前缀），并保留可重试入口、不清空已选路由；`quota`/`budget`/`limits` 字段不存在时隐藏预算区，不阻塞路由编辑与测试。
8. **测试环境说明**：`testWidgets` 中提案卡/管理页列表较长时使用较高的测试 surface（430×1100 / 430×2800）避免懒加载未构建；真机为可滚动列表。
9. **未改文件**：`ai_chat_page.dart`、`main.dart`、`profile_page.dart`、`ai_assistant_settings_page.dart`、`app_state.dart`、`pubspec.yaml` 均未触碰；`ai_chat_page.dart` 正在由 `chat-ux` 并行修改，应用 P2/P3 前请按 patch 文件中的锚点重新定位。
