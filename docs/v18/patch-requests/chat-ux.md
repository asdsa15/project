# chat-ux 跨代理改动请求（v1.8 §2.5D）

> 供 lead 汇总 / 其他代理知悉。chat-ux 只动了自己 scope 内的文件，本文件记录唯一一处 scope 外改动（`app/lib/services/api_client.dart`，纯增量）。

## 1. `app/lib/services/api_client.dart` — `streamAiChat` 新增可选参数 `contextReportId`

- 原因：`AiChatPage(contextReportId: ...)` 发送时需在 `POST /api/ai/chat` 请求体带 `context_report_id`（服务端校验报告归属并注入报告 facts）。
- 兼容性：新参数为可选命名参数，默认 `null`；为 `null`/空白时请求体不出现 `context_report_id` 键，既有调用方与旧服务端行为完全不变。
- 未改 `app_state.dart`（`AppState` 没有 `streamAiChat` 包装方法，chat 页直接调用 `widget.state.client.streamAiChat(...)`）。

精确 diff（已落盘，`streamAiChat` 内共 +3 行）：

```diff
   Stream<Map<String, dynamic>> streamAiChat({
     required http.Client transport,
     String? conversationId,
     required String message,
     bool webSearch = true,
     bool usePersonalData = true,
     String contextMode = 'auto',
     List<String>? images,
+    String? contextReportId,
   }) {
     return _streamAiSse(
       transport: transport,
       path: '/api/ai/chat',
       fallbackErrorMessage: 'AI 请求失败',
       body: {
         if (conversationId != null && conversationId.isNotEmpty)
           'conversation_id': conversationId,
         'message': message,
         'stream': true,
         'web_search': webSearch,
         'use_personal_data': usePersonalData,
         'context_mode': contextMode,
         if (images != null && images.isNotEmpty) 'images': images,
+        // v1.8：携带报告上下文（服务端校验报告归属后注入报告 facts）。
+        if (contextReportId != null && contextReportId.trim().isNotEmpty)
+          'context_report_id': contextReportId.trim(),
       },
     );
   }
```

## 2. 测试替身最小必要更新（因新增可选参数，override 签名需要兼容）

以下 3 个 `_FakeApi.streamAiChat` 重写只补了一个可选参数并在 `chatCalls` 中记录 `context_report_id`，测试断言未改：

- `app/test/ai_chat_v17_test.dart` — `_FakeAiApi.streamAiChat`
- `app/test/chat_redesign_test.dart` — `_FakeApi.streamAiChat`
- `app/test/ai_assistant_test.dart` — `_FakeApi.streamAiChat`

```diff
   Stream<Map<String, dynamic>> streamAiChat({
     required http.Client transport,
     String? conversationId,
     required String message,
     bool webSearch = true,
     bool usePersonalData = true,
     String contextMode = 'auto',
     List<String>? images,
+    String? contextReportId,
   }) {
     chatCalls.add({
       'conversation_id': conversationId,
       'message': message,
       'web_search': webSearch,
       'use_personal_data': usePersonalData,
       'context_mode': contextMode,
       'images': images,
+      'context_report_id': contextReportId,
     });
```

说明：`chat_redesign_test.dart`、`ai_assistant_test.dart` 不在 chat-ux 的 `ai_chat*` 命名内，但属于任务要求回归的 chat 测试；不补参数它们会编译失败，故做最小签名更新。若负责这两个文件的代理也改了同一处，合并时保留双方改动即可。

## 3. 无其他跨 scope 依赖

- 未新增 pubspec 依赖。
- 未改 `server/`、`app/lib/main.dart`、`tokens.dart`、`profile_page.dart`、`chat_composer.dart`。
- 服务端 `POST /api/ai/chat` 的 `context_report_id` 解析/归属校验由 server-ai 代理负责；前端只保证字段进入请求体。
