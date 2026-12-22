# vision-app patch-requests（v1.8→v2.0 识图 2.0 + 报告流式/下钻/追问）

> 来源代理：`vision-app`　｜　范围：只提请求，**未改** `trends_page.dart` / `ai_chat_page.dart` / `pubspec.yaml` / `server`。
> 当前状态：App 端代码均已可编译、测试通过；下面 1 条为「锦上添花」的下钻筛选接入，非阻塞。

---

## PR-1（建议，非阻塞）TrendsPage 消费报告下钻条件 `{route, filter:{category?, from?, to?}}`

**现状（已核实 `app/lib/pages/trends_page.dart:204-223`）**

```dart
enum TrendsView { finance, sleep, focus }

class TrendsPage extends StatelessWidget {
  final AppState state;
  final ReportService? reportService;
  final TrendsView initialView;      // 默认 TrendsView.finance
  const TrendsPage({super.key, required this.state, this.reportService, this.initialView = TrendsView.finance});
}
```

`TrendsPage` 目前只支持 `initialView`，没有消费分类/起止日期筛选的入口；`_TrendsBody`（同文件 `:1107` 起）的收支视图也没有对外的 filter 参数。

**调用方已经做好的（`app/lib/pages/report_detail_page.dart:1000-1018` `_openDrilldown`）**

点击 `report_drilldown_<idx>` 后 push 的是既有 `TrendsPage`（可编译、可跳转、落到「收支」视图），并把下钻条件放在 `RouteSettings` 里：

```dart
Navigator.of(context).push(
  MaterialPageRoute<void>(
    settings: RouteSettings(
      name: 'report_drilldown_${entry.route}',   // entry.route 目前只有 'transactions'
      arguments: <String, dynamic>{
        'route': entry.route,
        'filter': entry.filter,                  // Map：category? / from? / to?
        'reportId': _snapshot?.id ?? '',
      },
    ),
    builder: (_) => TrendsPage(state: state, reportService: widget.service, initialView: TrendsView.finance),
  ),
);
```

**请求（二选一即可，A 更显式；也可以两个都做）**

- **A. 构造参数**：给 `TrendsPage` 增加可选 `Map<String, dynamic>? initialFilter`（或专用小类 `ReportDrilldownFilter`）；lead 应用后只需在 `report_detail_page.dart:1011-1015` 的 `TrendsPage(...)` 里补一行 `initialFilter: entry.filter`（1 行，由 lead 或 vision-app 后续改均可）。
- **B. 读路由参数**：`TrendsPage` 在 `build`/`initState` 里用 `(ModalRoute.of(context)?.settings.arguments as Map?)?['filter']` 读取；这种情况 **调用方零改动**，dartdoc 约定与上面 `arguments` 结构一致即可。

**行为约定（若实现）**

- `category`（String，可空）：进入「收支」视图时预选该分类（预算/分类占比/流水列表按该分类过滤；分类不存在则忽略不报错）。
- `from` / `to`（String，可空，ISO 日期或 `YYYY-MM-DD`，服务端 drilldown 一般是 `YYYY-MM-DD`）：按日期范围（含首尾；`to` 按当天 23:59:59 处理）过滤流水/明细；无法解析则忽略该端。
- 需要有一个可见的「已按报告下钻筛选 / 清除筛选」入口，避免用户进去后被莫名过滤。
- 无 `arguments` 或 `filter` 为空时，行为与现在完全一致（既有 `trends_v17_test.dart` 不受影响）。

**涉及文件（均不在 vision-app 写范围）**：`app/lib/pages/trends_page.dart`（trends-chart 代理 / lead）；若用 A 方案再加 `app/lib/pages/report_detail_page.dart:1011-1015` 一行。
**验收**：从 `ReportDetailPage` 点「查看明细」后，落地页的筛选态与 `filter` 一致；`flutter test --no-pub test/trends_v17_test.dart` 仍全过。

---

## PR-2（无需改动）AiChatPage 的 `contextReportId` / `initialQuery`

已核实 `app/lib/pages/ai_chat_page.dart:351-370` **已有**可选参数 `contextReportId`（String?）与 `initialQuery`（String?），chat-ux 在途改动已落盘。`report_detail_page.dart:1020-1038` `_askAi` 直接调用：

```dart
AiChatPage(state: state, contextReportId: reportId.isNotEmpty ? reportId : null, initialQuery: prompt)
```

- `report_ask_ai`：`initialQuery = '请解读这份<报告类型>（<period_key>）的关键数字与异常，并给出可执行的建议。'`，`contextReportId = snapshot.id`（无 id 时 null）。
- `report_anomaly_ask_<idx>`：`initialQuery = '请解读这个异常项：<异常标题/全文>'`，同样带 `contextReportId`。
- 提醒：后续若 chat-ux 重命名/移除这两个参数或改语义（例如 `initialQuery` 改为 `initialPrompt`），只需同步改 `report_detail_page.dart:1020-1038` 一处；测试 `test/report_detail_v18_test.dart` 会跟着断言 `AiChatPage.contextReportId`。

---

## PR-3（无需改动）服务端接口已就绪，仅记录契约对齐

| 前端调用 | 服务端落盘位置 | 备注 |
|---|---|---|
| `POST /api/recognize-image`（`kind:'auto'\|'receipt'`, `images_base64`, `ocr_hint`） | `server/src/routes/recognize.ts:49` | 页面按响应 `detected_kind` / `receipt` / `fields` / `items` / `field_confidence` / `warnings` 容错解析 |
| `POST /api/receipts/commit` | `server/src/routes/v19-finance.ts:43` → `modules/v19/receipt-commit.ts` `commitReceipt` | 200 + `status:'completed'\|'partial'` + `steps:{transaction,shopping,pantry,prices}`；**partial 已在前端处理**：显示 `scan_commit_error`（含失败步骤的 `error.message` 与未完成步骤名），不显示「已入账」，按钮保持可用，再次提交同 `receipt_id` 仅重试失败步骤（服务端幂等）。409 `receipt_conflict` 等走异常 → `scan_commit_error` 且保留全部编辑 |
| `GET /api/receipts/commits/:receipt_id` | `v19-finance.ts:47` | 前端暂未使用（后续可用于「已入账」回显） |
| `POST /api/reports/generate-stream`（SSE：`facts` / `delta` / `done` / `error`，`data:` 行 + `: ping` 注释心跳） | `server/src/routes/reports.ts:240` | 非 2xx（如 404）或流内 `error` 或超时 → 页面回退 `service.generate`，并显示 `report-stream-degraded` 降级标记 |
