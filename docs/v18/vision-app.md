# vision-app 交付说明（识图 2.0 + 报告流式 / 下钻 / 追问）

> 方案对应：总方案 §3.3（识图 2.0）、§3.2（报告流式/下钻/追问）、§6 T18、§7 Batch 3/4
> 契约：`docs/v18/CONTRACT.md` §2（识别/报告/摘要）、§3（App 约定）；服务端以 `server/src/routes/recognize.ts`、`routes/reports.ts`、`routes/v19-finance.ts`（`/api/receipts/commit`）为准。
> 约束遵守：未改 `pubspec.yaml`、`ai_chat_page.dart`、`trends_page.dart`、服务端文件；未 `git commit`。仅改自己写范围内的文件 + `docs/v18/patch-requests/vision-app.md`。

---

## 1. 改动 / 新增文件

| 文件 | 类型 | 说明 |
|---|---|---|
| `app/lib/services/vision_preprocess_service.dart` | 新增（405 行） | `VisionPreprocessService`：迭代压缩到 ≤400KB + 可选端侧 OCR + 优雅降级；构造器注入 `compressFn` / `ocrFn` |
| `app/lib/widgets/vision/scan_receipt_models.dart` | 新增（375 行） | 纯数据层：`ReceiptDraft` / `ReceiptLine`（`fromJson` 容错解析、`toCommitPayload`）、`scanKindLabel`、`scanFieldLabel`、金额解析/格式化（`parseMoney` / `moneyRound` / `formatReceiptMoney` / `moneyInputText`） |
| `app/lib/services/report_stream_service.dart` | 新增（342 行） | `ReportStreamService`：`POST /api/reports/generate-stream` SSE 解析（`facts` / `delta` / `done` / `error`），`Stream<ReportStreamEvent>` |
| `app/lib/pages/universal_scan_page.dart` | 新增（2136 行） | `UniversalScanPage`：万能拍一拍（选图/模式切换/预处理/识别/auto 结果/小票核对与入账） |
| `app/lib/pages/report_detail_page.dart` | 修改（1505→1548 行） | 流式优先重新生成 + 失败回退旧 `generate` + 降级标记；`key_numbers` / `anomalies` 的 `drilldown` 入口；追问 AI；`ReportCenterPage` 透传 `streamService`。**所有既有公开类/构造/既有 key 与行为保留** |
| `app/test/universal_scan_v18_test.dart` | 新增 | 15 个用例（全部 fake 注入，不触真实相机/相册/ML Kit/网络） |
| `app/test/report_detail_v18_test.dart` | 新增 | 21 个用例（含 SSE 解析单测 + 流式/回退/drilldown/追问 widget 测试） |
| `docs/v18/vision-app.md` | 新增 | 本文件 |
| `docs/v18/patch-requests/vision-app.md` | 新增 | TrendsPage 下钻筛选 patch-request（非阻塞）+ 契约对齐记录 |

入口接线（既有，已核实无需改动）：`app/lib/main.dart:145` `builder: (_) => UniversalScanPage(state: _state)`；`TrendsPage` 右上角「报告中心」→ `ReportCenterPage` → 生成后进入 `ReportDetailPage`（带 `state` / `streamService`）。

---

## 2. `VisionPreprocessService`

```dart
const int kVisionMaxBytes = 400 * 1024;
const int kVisionOcrHintMaxChars = 20000;                 // 与服务端 zod 上限一致
const Duration kVisionOcrTimeout = Duration(seconds: 12); // 无 GMS 首次初始化可能卡住

typedef VisionCompressFn = Future<Uint8List?> Function(Uint8List bytes, {required int minWidth, required int minHeight, required int quality});
typedef VisionOcrFn = Future<String?> Function(Uint8List bytes, String? filePath);

class VisionPreprocessService {
  VisionPreprocessService({
    VisionCompressFn? compressFn,   // 默认 FlutterImageCompress.compressWithList(bytes, minWidth, minHeight, quality)
    VisionOcrFn? ocrFn,             // 默认 google_mlkit_text_recognition（原图路径存在时优先用文件，否则临时文件）
    int maxBytes = kVisionMaxBytes,
    bool enableOcr = true,
    List<VisionCompressStep>? steps, // 默认 kDefaultVisionCompressSteps
    Duration ocrTimeout = kVisionOcrTimeout,
  });

  Future<VisionPreprocessResult> process(XFile file, {bool? ocr});
  Future<VisionPreprocessResult> processBytes(Uint8List bytes, {String? name, String? mimeType, String? filePath, bool? ocr});
}
```

- **压缩阶梯** `kDefaultVisionCompressSteps`（质量 / 长边）：`85/2048 → 75/1600 → 65/1440 → 55/1280 → 45/1080 → 35/960 → 28/800 → 20/640 → 15/480`；实际 1–3 档通常达标。
- **结果** `VisionPreprocessResult`：`bytes / filePath / mimeType / originalBytes / compressedBytes / quality / degraded / degradedReason / ocrHint / ocrError / attempts`，派生 `withinLimit`、`hasOcrHint`、`ratio`。
- **规则**：
  - 原图 ≤400KB：不重编码，`quality=100, attempts=0, degraded=false`。
  - 逐档尝试：遇到首个 `out.length <= maxBytes` 即停；记录最终档质量与尝试档数；始终保留「目前最小」的结果。
  - **压缩插件缺失 / 平台异常**（`MissingPluginException`、`PlatformException`、返回空）：每档 try/catch；全失败 → 返回**原图** + `degraded=true` + `degradedReason`；部分档成功但都不达标 → 返回**最小结果** + `degraded=true`（提示已尝试 N 档）。
  - **端侧 OCR**（可选）：`try/catch` + `.timeout(ocrTimeout)`；无 GMS / 引擎未下载 / 超时 / 空文本 → `ocrHint=null`（`ocrError` 记简短原因），**不视为降级**；文本去空白并截断到 20000 字。
  - 读文件失败 / 空字节：抛 `VisionPreprocessException`（不是压缩降级）。
  - `formatVisionKb(bytes)`：`<1KB` 显示字节、`<1024KB` 显示整数 KB、更大显示 MB（页面提示用）。
- 不依赖真实插件即可单测（注入 `compressFn` / `ocrFn`）。

## 3. `UniversalScanPage`

```dart
typedef ScanImagePicker = Future<List<XFile>> Function(ImageSource source);
typedef ScanRecognizer = Future<Map<String, dynamic>> Function(ScanRecognizeRequest request);
typedef ScanReceiptCommitter = Future<Map<String, dynamic>> Function(Map<String, dynamic> payload);

class UniversalScanPage extends StatefulWidget {
  final AppState state;
  final VisionPreprocessService? preprocessService; // 默认自建
  final ScanImagePicker? picker;                    // 默认 image_picker（相机单选 / 相册多选）
  final ScanRecognizer? recognizer;                 // 默认 POST /api/recognize-image
  final ScanReceiptCommitter? receiptCommitter;     // 默认 POST /api/receipts/commit
  final int maxImages;                              // 默认 3（硬上限 3）
  final String initialMode;                         // 'auto'（默认）| 'receipt'
}
```

### 3.1 流程

1. **选图**：拍照 / 相册 → 每张走 `VisionPreprocessService.process`（端侧压缩 + OCR）→ 展示缩略图、文件名、`原图KB → 压缩KB · 质量 q · N 档`、是否达标、降级原因、OCR 提示（已提取 N 字 / 不可用 / 未提取到）。**最多 3 张**：相册多选截断到剩余名额并提示；已满再选被拦截并提示；可移除单张后补选。
2. **模式**：`auto` / `receipt` 分段切换（切换会清空结果但保留已选图片）。
3. **识别**：`POST /api/recognize-image`，body `{kind:'auto'|'receipt', images_base64:[纯 base64，无 data: 前缀], mime:'image/jpeg'（降级原图时按 MIME 推断）, ocr_hint?: 多图 OCR 文本合并（截断 20000 字），无则不带该键}`。
4. **auto 结果**：展示 `detected_kind`（`scan_detected_kind`，中文名由 `scanKindLabel` 映射）；`detected_kind == 'receipt'` 且响应含 `receipt` 对象 → **自动切到小票核对视图**；其他类型（快递 `package` / 课表 `exam|timetable` / 成绩 `grade` / 用药 `medication` / 心愿单 `wishlist` / 事件 `event` / 购物清单 `shopping` / 冰箱 `pantry` 等）→ 字段列表（字段中文名 `scanFieldLabel`，低置信 `field_confidence` 高亮）+ 明细列表 + 相应下一步动作按钮（`scan_action_<kind>`，复用既有页面构造：`PersonalExtrasPage(initialTab:)` / `SchedulePage` / `FamilyHubPage(initialTab:)` / `KitchenPage`）。`warnings` 提示框。识别结果带「AI 生成，请核对」免责声明。
5. **receipt 核对视图**：
   - 商户、消费时间、凭证号（`receipt_id`，服务端缺失时客户端生成并保持稳定，同票重试幂等）。
   - **商品行可编辑**：`name / qty / unit_price / line_total / is_food`（食材开关，可带 `est_shelf_days`）；增行 / 删行；行合计 = 行编辑值，用户可改。
   - **合计联动校验**：小计未手改时跟随行合计；实付未手改时 = 小计 − 优惠；优惠缺省按 0。校验规则（不通过则禁用「确认入账」并提示 `scan_receipt_mismatch`）：至少一条商品行、名称非空、数量 > 0、行金额格式正确、`|小计 − 行合计| ≤ 0.005`、实付格式正确且 `|实付 − (小计 − 优惠)| ≤ 0.005`；商户为空只是软提醒。
   - **`field_confidence` 低置信高亮**：`low`（或数值 < 0.6）/ 整组 `low` 的字段以橙色卡片 + 「低置信」标记提示（商品行按 `items.<i>.<field>` / `items.<i>` / `items` 逐级判定，另兼容 `items` 为 List 的写法）。
   - **命中提示**：`matched_payment_event_id` 非空 → 显示「命中已有支付事件」并默认勾选「关联到已有支付事件（只关联凭证、不重复记账）」，可取消（取消后提交不带 `matched_payment_event_id`，按新支出记一笔）；`matched_shopping_ids` 非空 → 显示购物清单命中项，默认全选，可逐项勾选。
   - **确认入账** `POST /api/receipts/commit`，payload：`{receipt_id, merchant, occurred_at, subtotal, discount, paid_amount, items:[{name, qty, unit_price, line_total, is_food, est_shelf_days?}], matched_payment_event_id?, matched_shopping_ids:[选中的 id]}`（金额单位元，两位小数；单价/行金额未知为 null）。
   - **成功**：`scan_commit_success` 横幅，逐项展示 `transaction`（已记一笔支出 ¥x / 已关联现有支付事件，未重复记账 ¥x）、`shopping`（勾选 N 项）、`pantry`（入冰箱 N 项）、`prices`（记录价格 N 条），按钮变「已入账」并锁定。
   - **200 + `status:'partial'`（部分步骤失败）**：不显示「已入账」；`scan_commit_error` 展示每个失败步骤的 `error.message` 与未完成步骤（如「食材入冰箱失败（…）；记录商品价格失败（…）……再次点『确认入账』只会重试食材入冰箱、记录商品价格」）；按钮保持可用，编辑全部保留；再次提交同一 `receipt_id`，服务端只重跑失败步骤。
   - **异常**（404/405/501 路由未开放、409 `receipt_conflict`、网络错误等）：`scan_commit_error` 显示原因 + 「你的商户、商品行与合计编辑均已保留，可修改后重试。」——**不丢任何用户编辑**，按钮可重试。

### 3.2 关键 Key（`scan_*`）

| 区域 | Key |
|---|---|
| 模式 | `scan_mode_auto`、`scan_mode_receipt` |
| 选图 / 提交 | `scan_pick_camera`、`scan_pick_gallery`、`scan_submit`、`scan_images_empty`、`scan_preprocessing`、`scan_reset` |
| 图片列表 | `scan_image_<i>`、`scan_image_meta_<i>`、`scan_image_degraded_<i>`、`scan_image_ocr_<i>`、`scan_remove_image_<i>` |
| 状态 | `scan_recognizing`（loading 卡片）、`scan_error`（识别错误横幅） |
| auto 结果 | `scan_detected_kind`、`scan_result_view`、`scan_result_empty`、`scan_field_<key>`、`scan_warnings`、`scan_item_<i>`、`scan_action_<kind>`、`scan_result_disclaimer` |
| 小票核对 | `scan_receipt_view`、`scan_receipt_low_confidence`、`scan_receipt_merchant`、`scan_receipt_occurred_at`、`scan_receipt_id`、`scan_receipt_item_<i>`、`scan_receipt_item_name_<i>`、`scan_receipt_item_qty_<i>`、`scan_receipt_item_unit_price_<i>`、`scan_receipt_item_line_total_<i>`、`scan_receipt_item_food_<i>` / `scan_receipt_item_food_row_<i>`、`scan_receipt_item_remove_<i>`、`scan_receipt_item_add`、`scan_receipt_items_empty`、`scan_receipt_subtotal`、`scan_receipt_discount`、`scan_receipt_paid`、`scan_receipt_line_sum`、`scan_receipt_totals_ok`、`scan_receipt_mismatch`、`scan_receipt_hints` |
| 支付/清单命中 | `scan_receipt_matched_payment`、`scan_receipt_link_payment`、`scan_receipt_matched_shopping`、`scan_receipt_shopping_row_<i>`、`scan_receipt_shopping_<i>` |
| 入账 | `scan_commit_receipt`、`scan_commit_error`、`scan_commit_success` |

## 4. `ReportStreamService`

```dart
class ReportStreamEvent {
  final String type;                 // 取 JSON 内 type，缺失时取 SSE event: 行：facts | delta | done | error
  final Map<String, dynamic> data;
  bool get isFacts / isDelta / isDone / isError;
  List<({String label, String value})> get keyNumbers; // facts.data.key_numbers_items 或 key_numbers 字符串
}
class ReportStreamException implements Exception { final String message; final int? statusCode; final String? code; }

class ReportStreamService {
  ReportStreamService({required String baseUrl, required String apiKey, http.Client? client,
      Duration connectTimeout = const Duration(seconds: 90), Duration idleTimeout = const Duration(seconds: 90)});
  Stream<ReportStreamEvent> streamGenerate({required String type, String? date, String? period, bool force = true, bool skipLlm = false});
}
```

- `POST {baseUrl}/api/reports/generate-stream`，头 `Content-Type: application/json`、`Accept: text/event-stream`、`X-API-Key`（非空时）；body 仅带非空参数：`{type, date?, period?, force, skip_llm?}`（`skipLlm=true` 时带 `skip_llm`）。
- 解析：按行读取，`data:` 行累积（多行 `data:` 以 `\n` 拼接），空行派发事件；忽略 `:` 注释心跳（`: ping`）；兼容 `event:` 行与带/不带 `data: ` 空格；跨 chunk 半行拼接；JSON 解析失败 / 无 `type` 的 `data` 容错跳过或按 `event:` 兜底。
- 终止语义：非 2xx → 读取响应体 `message/error` 后以 `ReportStreamException(message, statusCode)` 错误结束；`error` 事件 → 发出该事件（`isError`，data 带 `code/message`）后结束；`done` → 发出后立即结束；连接超时 / 两行之间空闲超过 `idleTimeout` → `ReportStreamException`；订阅取消 → 关连接。
- 实现说明：刻意不用 `async*` + `await for` + `yield` —— 实测在 `flutter_test` 的 FakeAsync 下 `async*` 生成器在 `yield` 之后的 `return/throw` 收尾不传达（普通 `async` 下正常），消费者会永远挂起。改为同步 `StreamController` 透传上游事件/错误/done，两种环境行为一致（见服务内注释 `report_stream_service.dart:106-109`）。

## 5. `ReportDetailPage` / `ReportCenterPage` 改动

- **构造**：`ReportDetailPage({super.key, snapshot, service, type, periodKey, state, streamService})` —— 新增的 `state`（既有 v1.8 入口用）与 `streamService` 均可选；旧调用方不传时行为不变（走旧 `generate`，不出现流式降级标记；追问/下钻入口隐藏）。`ReportCenterPage` 新增可选 `streamService`，生成后进入详情时透传 `state` 与 `streamService`（为空时按 `_service.baseUrl/apiKey` 自建）。
- **重新生成（`report-generate-button` 等既有 key 保留）**：`streamService != null` 时优先 `streamGenerate(type, period: periodKey, force: true)`：
  1. `facts`：先把 `key_numbers`（`key_numbers_items`）渲染出来（`_streamPreview` 预览快照），状态文案「已保存的关键数字」；
  2. `delta`：正文逐段追加（`report-stream-status` 进度提示）；
  3. `done`：`done` 事件带 `snapshot` 则归一为 `ReportSnapshot`（`report` 字段兼容）；只带 `snapshot_id` 时先按其构建再 `getSnapshot` 刷新；都没有则 `service.getSnapshot(type, key)` 刷新为最终快照 → 清预览 → SnackBar「已生成新版本 vN」。
- **失败回退**：非 2xx（含 **404** 路由未开放）、流内 `error`、流在 `done` 前结束（超时/断开）、或 `facts/delta` 解析不出可用结果 → 统一 catch：丢弃半成品预览，`_streamFellBack = true`、`_streamFallbackNote = 失败原因`，回退旧 `service.generate(type: type, key: key, force: true)`；旧生成成功则展示回退快照 + SnackBar 标注「流式不可用，已回退普通生成」；旧生成也失败则 `report-detail-gen-error` 显示原因，保留旧快照与降级标记。降级标记 key：`report-stream-degraded`（文案「已降级 · <原因>」）；若服务端快照自带 `degraded` 也保留原 `report-degraded-banner`。
- **下钻（`drilldown: {route:'transactions', filter:{category?, from?, to?}}`）**：`key_numbers` 与 `anomalies` 条目带 `drilldown` 且 `route == 'transactions'` 时显示「查看明细」入口（`report_drilldown_<idx>`，idx = 该条目在 `key_numbers` / `anomalies` 列表中的下标；卡片 `report-drilldown-card`）与筛选摘要（`分类：…` `日期：from ~ to`；也兼容 `key_numbers` 为 `{label, value, type:'expense', drilldown}` 对象）。点击 → `Navigator.push` 到现有 `TrendsPage(state: state, reportService: widget.service, initialView: TrendsView.finance)`，并在 `RouteSettings(name:'report_drilldown_transactions', arguments:{'route':'transactions','filter':{...},'reportId':snapshot.id})` 中透传条件（**待 TrendsPage 消费，见 patch-request**；当前可正常跳转到收支视图，不崩溃）。旧快照无 `drilldown` 时不显示卡片（零回归）。
- **追问 AI**：
  - 主按钮 `report_ask_ai`：`AiChatPage(state: state, contextReportId: snapshot.id, initialQuery: '请解读这份<报告类型>（<period_key>）的关键数字与异常，并给出可执行的建议。')`。
  - 异常项按钮 `report_anomaly_ask_<idx>`：`initialQuery = '请解读这个异常项：<异常标题/全文>'`，同样带 `contextReportId`。
  - 已核实当前 `AiChatPage` 构造支持 `contextReportId` 与 `initialQuery`（无 `initialPrompt`）；`state == null`（旧调用）时追问/下钻按钮隐藏。

### 5.1 新增 key（`report_*` / `report-*`）

`report_ask_ai`、`report-stream-status`、`report-stream-degraded`、`report-drilldown-card`、`report_drilldown_<idx>`、`report_anomaly_ask_<idx>`、`report-detail-gen-error`（失败文案）；既有的 `report-generate-button`、`report-detail-generate`、`report-detail-generating`、`report-detail-loading`、`report-detail-error`、`report-detail-retry`、`report-detail-header`、`report-degraded-banner`、`report-truncated-banner`、`report-figures-card`、`report-section-<key>`、`report-center-*`、`report-history-<id>` 等全部保留。

---

## 6. 服务端字段依赖

| 接口 | 依赖字段（容错读取） |
|---|---|
| `POST /api/recognize-image` 请求 | `kind`（'auto'\|'receipt'）、`images_base64`（纯 base64 数组，≤3 张）、`mime`、`ocr_hint?`（≤20000 字） |
| 响应（auto） | `detected_kind`（缺省回退 `kind`；`'timetable'` 视同 `'exam'`）、`fields`（Map）、`items`（List）、`field_confidence`（Map<String,'high'\|'medium'\|'low'\|数值>）、`warnings`（List/String）、`receipt`（小票对象） |
| 响应（receipt 对象） | `receipt_id?`、`merchant`、`occurred_at`（字符串）、`subtotal`、`discount`、`paid_amount`、`items[]`（`name`、`qty`（字符串或数字）、`unit_price`、`line_total`、`is_food`、`est_shelf_days`）、`field_confidence`、`matched_payment_event_id?`、`matched_shopping_ids?`（List）、`matched_shopping_items?`（可选：`[{id,name,qty?}]`）、`warnings?`；响应顶层或 `receipt` 内的 `field_confidence` 都读 |
| `POST /api/receipts/commit` 请求 | `receipt_id`、`merchant`、`occurred_at`、`subtotal`、`discount`、`paid_amount`、`items[]{name,qty,unit_price,line_total,is_food,est_shelf_days?}`、`matched_payment_event_id?`（仅勾选关联时）、`matched_shopping_ids`（仅勾选项） |
| `POST /api/receipts/commit` 响应 | `ok`、`status`（`completed`\|`partial`）、`pending_steps`、`completed_steps`、`idempotent`、`transaction{ok,action,created,linked,amount\|paid_amount,error?}`、`shopping{marked\|done\|count}`、`pantry{added\|count}`、`prices{recorded\|count}`、各步骤 `error{code,message}` |
| `POST /api/reports/generate-stream` 请求 | `{type, date?, period?, force:true, skip_llm?}`（`period` 为周期键如 `2025-W48` / `2025-11-28` / `2025-11`） |
| SSE 事件 | `event: facts` → `{type:'facts', report_id?, snapshot_id?, type?, period?, key_numbers?, key_numbers_items?:[{label,value}], ...}`；`event: delta` → `{type:'delta', text? \| delta? \| content?}`（任一字段名容错）；`event: done` → `{type:'done', snapshot?:{...}, report?:{...}, snapshot_id?}`；`event: error` → `{type:'error', code?, message?}`；注释 `: ping` 心跳 |
| 报告快照（用于下钻/追问） | `id`、`type`、`period_key`、`key_numbers[]`（字符串或 `{label,value,type?,drilldown?}`）、`anomalies[]`（字符串或 `{title\|text\|message..., drilldown?}`）、`key_numbers[].drilldown` / `anomalies[].drilldown` = `{route:'transactions', filter:{category?, from?, to?}}` |

> 服务端实现位置：`server/src/routes/recognize.ts:49`、`server/src/routes/reports.ts:240`、`server/src/routes/v19-finance.ts:43`（`commitReceipt` 在 `server/src/modules/v19/receipt-commit.ts`）。

---

## 7. patch-requests

详见 `docs/v18/patch-requests/vision-app.md`：

1. **PR-1（建议、非阻塞）**：`TrendsPage` 消费下钻筛选 `{category?, from?, to?}` —— 现状 `TrendsPage({state, reportService, initialView})` 只支持 `initialView`，无 filter 参数；调用方已把 `{'route','filter','reportId'}` 放进 `RouteSettings.arguments` 并以 `name:'report_drilldown_transactions'` 推入，可落到收支视图。请求 trends-chart/lead 增加可选 `initialFilter`（或读取路由参数）；行为约定与验收见 patch-request。
2. **PR-2（无需改动）**：`AiChatPage` 已有 `contextReportId` / `initialQuery`，追问已直接使用；若后续重命名只需同步 `report_detail_page.dart:1020-1038`。
3. **PR-3（无需改动）**：三个服务端接口均已落盘；`/api/receipts/commit` 的 `partial` 语义已按服务端契约在前端处理。

---

## 8. 测试

### 8.1 `app/test/universal_scan_v18_test.dart`（15 用例，全 fake 注入）

- **VisionPreprocessService（6）**：① 迭代压缩到 ≤400KB（注入逐级压缩 85→900KB / 75→620KB / 65→360KB，断言恰好 3 档、最终质量 65、`originalBytes/compressedBytes` 与 `ocrHint`）；② 原图已 ≤400KB 不压缩不降级、仍 OCR；③ OCR 抛异常 → `ocrHint=null` 且非降级；④ 压缩插件 `PlatformException` → 捕获并返回原图 + `degraded=true` + 原因，OCR 仍尝试；⑤ 所有档位仍超限 → 返回最小结果 + `degraded=true`；⑥ 空字节 → `VisionPreprocessException`。
- **auto 小票自动进入核对视图（1）**：`kind:'auto'` 请求 → 响应 `detected_kind:'receipt'` → 自动展示可编辑行、`scan_receipt_view`、低置信高亮（`scan_receipt_low_confidence` / 「低置信」标签）、命中支付事件与购物清单提示；请求体含 `images_base64` 纯 base64、`ocr_hint`、`kind:'auto'`。
- **小票核对与提交（3）**：行编辑自动联动 subtotal/paid、增删行、食材开关、小计不一致拦截、**提交 payload 与编辑后行/合计一致**（`items[].name/qty/unit_price/line_total/is_food`、`subtotal/discount/paid_amount`、`receipt_id`）；命中已有支付事件默认勾选关联（带 `matched_payment_event_id`、勾选项 `matched_shopping_ids`），取消后不带该键且仍带勾选的清单项；优惠为空/为 0 时实付=小计；小计被手改到与行合计不一致时拦截（按钮禁用）并提示，改回一致后通过。
- **多图上限 3 张（2）**：相册一次选 5 张只保留前 3；满 3 再选被拦截提示；移除后可补选；多图 `ocr_hint` 合并提交；auto 识别到课表 → 字段 + 明细列表 + 「查看课程表」动作按钮。
- **端侧降级提示（2）**：压缩插件异常 → 显示原图与降级提示（`1200KB → 1200KB · 质量 100`、`scan_image_degraded_0`、OCR 不可用文案）、仍可用原图完成识别（请求为原图 base64、无 `ocr_hint` 键）；识别接口报错 → `scan_error` 横幅、保留已选图片、重试成功恢复正常。
- **partial 回执（1）**：服务端 200 + `status:'partial'`（pantry/prices 失败）→ `scan_commit_error` 列出失败步骤原因与「只会重试 …」提示、**不显示** `scan_commit_success`、按钮保持可点、编辑保留；重试同一 `receipt_id` + 保留编辑；`completed` 后才显示成功横幅（含「已记一笔支出 ¥45.00」「购物清单已勾选 1 项」）并锁按钮。

（另含：确认入账路由 404/未开放时 `scan_commit_error` 显示降级原因且保留编辑——见「小票核对与提交」组内断言与 `scan_commit_error` 用例。）

### 8.2 `app/test/report_detail_v18_test.dart`（21 用例）

- **ReportStreamService · SSE 解析（3）**：按 `data:` 行解析 `facts/delta/done`、忽略 `: ping` 心跳、跨 chunk 行拼接；非 2xx（404）抛 `ReportStreamException`（带 `statusCode` 与服务端 `message`）；`event: error` 作为最后事件发出（`isError` + `code/message`）后流正常结束。
- **ReportDetailPage · 流式重新生成（8）**：① **先渲染 facts 关键数字，再逐段追加 delta 正文，done 后刷新为最终 snapshot**；② done 不带 snapshot → 按 `snapshot_id` + `report` 归一，缺失时 `getSnapshot` 刷新；③ 流式接口 404 → 回退旧 `service.generate`、显示 `report-stream-degraded` 降级标记、展示回退快照；④ 流中途 `error` → 丢弃半成品预览、回退旧 generate + 降级标记；⑤ 流未收到 done 就结束 → 按失败回退；⑥ 流失败且旧 generate 也失败 → `report-detail-gen-error` + 降级标记、旧快照保留；⑦ 未注入 `streamService` 的旧调用方 → 走旧 generate，无降级标记；⑧ 未传 snapshot 按 `type + periodKey` 加载，流式生成后可刷新。
- **ReportDetailPage · drilldown 下钻（4）**：`key_numbers` / `anomalies` 带 transactions 下钻 → 「查看明细」入口与筛选摘要；**点击 `report_drilldown_0` → push 到 `TrendsPage`（收支视图）且 `RouteSettings.arguments['filter']`（category/from/to）完整透传**；`key_numbers` 为 `{type:'expense', drilldown:{from,to}}` 与 anomaly 的下钻入口都可点击；无 drilldown 的旧快照不显示下钻卡片。
- **ReportDetailPage · 追问 AI（4）**（按当前真实 `AiChatPage` 构造断言）：主「追问 AI」→ 打开的 `AiChatPage.contextReportId == 快照 id`、`initialQuery` 带报告类型与周期，且发送消息时请求透传 `context_report_id`；异常项「追问」→ `initialQuery` 含异常项标题与筛选摘要、`contextReportId` 为快照 id；预算类异常（无账本下钻）也可追问；未传 `state` 的旧调用隐藏追问与下钻入口、不崩溃。
- **ReportCenterPage · 入口并接入流式（1）**：生成后进入详情页，详情页带上 `state` 与 `streamService`，可直接追问（打开 `AiChatPage` 带 `contextReportId`）。
- 尾部的 `test('noop')` 为占位用例（无害）。

### 8.3 验证命令与实际结果（2026-12-21，工作目录 `D:\AI AL\lifeos\app`，Flutter 3.x / Dart 3.11.0）

```powershell
# ① 新增测试（36 用例）
flutter test --no-pub test/universal_scan_v18_test.dart test/report_detail_v18_test.dart
#  -> 00:06 +36: All tests passed!

# ② 静态分析（6 个文件）：0 error / 0 warning，仅 7 条 info
flutter analyze --no-pub lib/services/vision_preprocess_service.dart lib/services/report_stream_service.dart `
  lib/pages/universal_scan_page.dart lib/pages/report_detail_page.dart `
  test/universal_scan_v18_test.dart test/report_detail_v18_test.dart
#  -> Analyzing 6 items... 7 issues found. (0 error, 0 warning)
#     info: 4× deprecated_member_use（package:flutter/material.dart 在 Flutter 3.47 的弃用提示，
#           涉及 report_detail_page.dart:3、universal_scan_page.dart:14 及两个测试文件，
#           与本次改动无关 / 既有导入风格，未改）
#     info: report_stream_service.dart:88 prefer_initializing_formals
#     info: universal_scan_v18_test.dart:120,121 use_null_aware_elements（测试辅助 map 的写法）

# ③ 既有回归：test/*report*_test.dart 中既有的 reports_v16_test.dart + trends_v17_test.dart
flutter test --no-pub test/reports_v16_test.dart test/trends_v17_test.dart
#  -> 00:02 +32: All tests passed!

# 参考：单独跑新识图测试 -> 00:03 +15: All tests passed!
```

> 备注：`test/*report*_test.dart` 命中 `reports_v16_test.dart`（既有）与 `report_detail_v18_test.dart`（新增，已含在 ①）；`trends_v17_test.dart` 为既有。未新增/修改其它测试文件。

---

## 9. 未完成 / 降级点 / 说明

1. **下钻筛选未在 TrendsPage 生效**（非阻塞）：点击「查看明细」可跳转到 `TrendsPage` 收支视图，`filter` 经 `RouteSettings.arguments` 透传，但 `TrendsPage` 尚不消费（他人 scope，已提 PR-1）。这是唯一的功能性缺口。
2. **AiChatPage 首条消息自动发送**：取决于 `chat-ux` 对 `initialQuery` 的实现（当前 `AiChatPage` 已有该参数并会带入输入/发送，测试已断言 `contextReportId` 与 `initialQuery` 被传入）；panel 端 `context_report_id` 透传依赖 chat-ux 在途改动。
3. **FlutterImageCompress / ML Kit 真实平台通道未在单测中执行**（按任务要求全部 fake 注入）；真机上首次 OCR 可能较慢，已用 12s 超时兜底（超时则 `ocrHint=null`，云端仍识别）。图片压缩后若仍超 400KB 或插件异常，按降级策略上传原图/最小结果并在 UI 明示。
4. **`/api/receipts/commit` 的 `partial` 回执**：已处理（不误报已入账、可重试、保留编辑）；客户端不传 `steps`（由服务端默认全步并自动只重跑失败步骤）。
5. **多图**：最多 3 张（与服务端上限一致）；`ocr_hint` 为多张 OCR 文本合并后截断 20000 字。
6. **analyze 的 7 条 info** 非 error/warning：4 条是 Flutter SDK 对 `material.dart` 的整体弃用提示，1 条 `prefer_initializing_formals`，2 条测试里 `use_null_aware_elements`；为保持与仓库现有导入/写法一致未改。
7. **未做**：`GET /api/receipts/commits/:receipt_id` 的已入账回显（服务端已有，前端暂未接）；报告流式生成中的气泡逐字动画（目前为按 `delta` 段追加的预览正文 + 进度文案）。
