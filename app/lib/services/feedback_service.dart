// §13.2 / §13.5 用户反馈与报障服务（离线优先，默认不上传）。
//
// - 分类覆盖：无响应/慢/结果不对/重复/丢失/异常退出/建议 + §13.5 家庭意见箱的
//   故障/想法/好用/希望更方便；
// - 自动填充仅采用字段白名单：时间、App 版本/构建、平台与系统、页面、动作、
//   网络提示（由最近请求指标推断，不引入新依赖）、最近操作与请求号（脱敏）、
//   最近异常摘要（仅类型/计数/页面）；
// - 绝不自动采集：原始 URL、令牌/密钥、账单、定位、聊天正文、用户输入正文；
//   反馈正文由用户本人填写，导出前仍做明显密钥/URL/长数字脱敏；
// - 首版支持离线预览、复制到剪贴板、导出 JSON 文件；不包含上传实现（需后续
//   由本人确认可见范围与过期时间后再接入）；
// - 导出文件附带故障单模板（含五分钟分诊清单）。
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../utils/app_version.dart';
import 'api_metrics.dart';
import 'error_log_store.dart';
import 'operation_trace.dart';

/// 反馈分类与 §13.5 家庭意见箱四分类映射。
class FeedbackCategories {
  const FeedbackCategories._();

  static const String fault = '故障';
  static const String unresponsive = '无响应';
  static const String slow = '慢';
  static const String wrongResult = '结果不对';
  static const String duplicate = '重复';
  static const String lost = '丢失';
  static const String crashExit = '异常退出';
  static const String idea = '想法';
  static const String good = '好用';
  static const String moreConvenient = '希望更方便';
  static const String suggestion = '建议';

  static const List<String> all = <String>[
    fault,
    unresponsive,
    slow,
    wrongResult,
    duplicate,
    lost,
    crashExit,
    idea,
    good,
    moreConvenient,
    suggestion,
  ];

  /// 映射到家庭意见箱四分类：故障 / 想法 / 好用 / 希望更方便。
  static String groupOf(String category) {
    switch (category) {
      case good:
        return '好用';
      case idea:
      case suggestion:
        return '想法';
      case moreConvenient:
        return '希望更方便';
      case fault:
      case unresponsive:
      case slow:
      case wrongResult:
      case duplicate:
      case lost:
      case crashExit:
      default:
        return '故障';
    }
  }

  static bool isFault(String category) => groupOf(category) == '故障';
}

/// 脱敏明显密钥/URL/长数字串（用于反馈正文与元数据自动填充）。
String redactSensitiveText(String input, {int maxLength = 4000}) {
  var t = input;
  t = t.replaceAll(
    RegExp(r'https?://[^\s]+', caseSensitive: false),
    '<url>',
  );
  t = t.replaceAllMapped(
    RegExp(
      r'(X-API-Key|x-api-key|api[_-]?key|access[_-]?token|refresh[_-]?token|token|secret|password|passwd|authorization)\s*[:=]\s*[^\s,;&"}]+',
      caseSensitive: false,
    ),
    (m) => '${m.group(1)}=<已脱敏>',
  );
  t = t.replaceAll(RegExp(r'\blof_[A-Za-z0-9_-]{4,}'), 'lof_<已脱敏>');
  t = t.replaceAll(RegExp(r'\d{11,}'), '<数字已脱敏>');
  if (t.length > maxLength) t = '${t.substring(0, maxLength)}…';
  return t;
}

/// 故障单 Markdown 模板（含五分钟分诊清单；不含证据原文时用占位提示）。
String buildFaultMarkdown({
  String title = '',
  String severity = '',
  String scope = '',
  String firstVersion = '',
  String repro = '',
  String cause = '',
  String fixVersion = '',
  String testCase = '',
  String rollback = '',
  String evidence = '',
}) {
  String orPending(String v) => v.trim().isEmpty ? '（待补充）' : v.trim();
  final b = StringBuffer()
    ..writeln('# 故障单：${orPending(title)}')
    ..writeln()
    ..writeln('## 基本信息')
    ..writeln('- 影响范围：${orPending(scope)}')
    ..writeln('- 严重度：${orPending(severity)}')
    ..writeln('- 首次版本：${orPending(firstVersion)}')
    ..writeln('- 修复版本：${orPending(fixVersion)}')
    ..writeln()
    ..writeln('## 复现条件')
    ..writeln(orPending(repro))
    ..writeln()
    ..writeln('## 原因')
    ..writeln(orPending(cause))
    ..writeln()
    ..writeln('## 回归用例')
    ..writeln(orPending(testCase))
    ..writeln()
    ..writeln('## 回退方式')
    ..writeln(orPending(rollback))
    ..writeln()
    ..writeln('## 证据（脱敏）')
    ..writeln(orPending(evidence))
    ..writeln()
    ..writeln('## 五分钟分诊（勾选判断，证据不足标未知）')
    ..writeln('- [ ] 手机：系统版本 / 权限 / 存储 / 重启后是否复现')
    ..writeln('- [ ] 网络：Wi-Fi / 蜂窝 / 弱网 / 离线是否复现')
    ..writeln('- [ ] 服务端：健康接口、/api/me 与版本是否正常')
    ..writeln('- [ ] 同步：单资源失败还是整轮失败（见诊断页分资源状态）')
    ..writeln('- [ ] 外部调用：模型 / 地图 / 识别 / 通知等第三方是否超时')
    ..writeln('- [ ] 未知：证据不足，保留现场与日志后再判断');
  return b.toString().trimRight();
}

/// 一条反馈的导出信封（字段白名单，无原始密钥/URL/正文自动填充）。
class FeedbackEnvelope {
  final DateTime createdAt;
  final String category;
  final String group;
  final String text;
  final Map<String, dynamic> metadata;
  final String faultTemplate;

  const FeedbackEnvelope({
    required this.createdAt,
    required this.category,
    required this.group,
    required this.text,
    required this.metadata,
    required this.faultTemplate,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
    'format': 'lifeos_feedback',
    'format_version': 1,
    'created_at': createdAt.toUtc().toIso8601String(),
    'category': category,
    'feedback_group': group,
    'text': text,
    'metadata': metadata,
    'fault_template': faultTemplate,
  };

  String toPrettyJson() =>
      const JsonEncoder.withIndent('  ').convert(toJson());
}

/// 反馈服务：自动填充、故障单模板、离线导出（默认不上传）。
class FeedbackService {
  const FeedbackService._();

  /// 由最近请求指标推断网络提示（不引入 connectivity 等新依赖）。
  static String networkHintFromMetrics() {
    final recent = ApiMetrics.instance.recent(limit: 1);
    if (recent.isEmpty) return 'unknown';
    final e = recent.first;
    switch (e.outcome) {
      case 'ok':
        return 'ok';
      case 'timeout':
        return 'timeout';
      case 'network_error':
        return 'network_error';
      case 'rate_limited':
        return 'rate_limited';
      case 'http_error':
      case 'server_error':
        return 'http_error';
      default:
        return e.outcome;
    }
  }

  /// 组装白名单元数据（时间、构建、平台、页面、动作、网络提示、最近操作/请求号、最近异常）。
  static Map<String, dynamic> collectMetadata({
    String page = '',
    String action = '',
    String? connectionState,
    String? lastSyncAt,
    List<String> failedResources = const <String>[],
    int pendingOutbox = 0,
    int failedOutbox = 0,
    int chatPending = 0,
    String? serverVersion,
    bool includeErrors = false,
    DateTime? now,
  }) {
    final ts = now ?? DateTime.now();
    final ops = OperationTraceStore.instance
        .recent(limit: 5)
        .map((e) => e.toJson())
        .toList(growable: false);
    final requests = ApiMetrics.instance.recent(limit: 8);
    final requestIds = <String>[
      for (final r in requests)
        if (r.requestId.isNotEmpty) r.requestId,
    ];
    final slowest = <Map<String, dynamic>>[];
    if (requests.isNotEmpty) {
      final sorted = List<ApiMetricEntry>.of(requests)
        ..sort((a, b) => b.durationMs.compareTo(a.durationMs));
      for (final r in sorted.take(3)) {
        slowest.add(<String, dynamic>{
          'method': r.method,
          'path_template': r.pathTemplate,
          'duration_ms': r.durationMs,
          'outcome': r.outcome,
          'status_code': r.statusCode,
          'error_code': r.errorCode,
        });
      }
    }
    final errors = <Map<String, dynamic>>[];
    if (includeErrors) {
      for (final e in ErrorLogStore.instance.entries.take(3)) {
        errors.add(<String, dynamic>{
          'error_type': e.errorType,
          'source': e.source,
          'page': e.page ?? '',
          'count': e.count,
          'last_at': e.lastAt.toUtc().toIso8601String(),
        });
      }
    }
    final platform = Platform.isAndroid
        ? 'android'
        : Platform.isIOS
        ? 'ios'
        : Platform.isWindows
        ? 'windows'
        : Platform.operatingSystem;
    final osVersion =
        redactDiagnosticText(Platform.operatingSystemVersion, maxLength: 60);
    return <String, dynamic>{
      'time': ts.toUtc().toIso8601String(),
      'app_version': kAppVersion,
      'app_build': kAppBuildTag,
      'platform': platform,
      'os_version': osVersion,
      'page': redactDiagnosticText(page, maxLength: 60),
      'action': redactDiagnosticText(action, maxLength: 80),
      'network_hint': networkHintFromMetrics(),
      'connection_state': connectionState ?? 'unknown',
      'last_sync_at': lastSyncAt ?? '',
      'failed_resources': failedResources.take(12).toList(growable: false),
      'pending_outbox': pendingOutbox,
      'failed_outbox': failedOutbox,
      'chat_pending': chatPending,
      'server_version': (serverVersion ?? '').trim(),
      'recent_operation_ids': [
        for (final o in OperationTraceStore.instance.recent(limit: 5)) o.opId,
      ],
      'recent_operations': ops,
      'recent_request_ids': requestIds,
      'slowest_requests': slowest,
      'recent_errors': errors,
      'screenshot_attached': false,
      'uploaded': false,
    };
  }

  /// 生成反馈信封：正文脱敏 + 白名单元数据 + 故障单模板（故障分类附预填证据）。
  static FeedbackEnvelope buildEnvelope({
    required String category,
    required String text,
    String page = '',
    String action = '',
    bool includeErrorContext = false,
    String? connectionState,
    String? lastSyncAt,
    List<String> failedResources = const <String>[],
    int pendingOutbox = 0,
    int failedOutbox = 0,
    int chatPending = 0,
    String? serverVersion,
    Map<String, dynamic>? extraMetadata,
    DateTime? now,
  }) {
    final ts = now ?? DateTime.now();
    final cat = FeedbackCategories.all.contains(category)
        ? category
        : FeedbackCategories.fault;
    final group = FeedbackCategories.groupOf(cat);
    final cleanText = redactSensitiveText(text.trim());
    final metadata = collectMetadata(
      page: page,
      action: action,
      connectionState: connectionState,
      lastSyncAt: lastSyncAt,
      failedResources: failedResources,
      pendingOutbox: pendingOutbox,
      failedOutbox: failedOutbox,
      chatPending: chatPending,
      serverVersion: serverVersion,
      includeErrors: includeErrorContext,
      now: ts,
    );
    if (extraMetadata != null && extraMetadata.isNotEmpty) {
      for (final entry in extraMetadata.entries) {
        final k = entry.key.trim();
        if (k.isEmpty || metadata.containsKey(k)) continue;
        final v = entry.value;
        metadata[k] = v is String ? redactSensitiveText(v, maxLength: 200) : v;
      }
    }
    final evidence = <String>[
      '分类：$cat（意见箱分组：$group）',
      '时间：${ts.toLocal().toIso8601String()}',
      '构建：$kAppBuildTag',
      if (page.trim().isNotEmpty) '页面：$page',
      if (action.trim().isNotEmpty) '动作：$action',
      if (cleanText.isNotEmpty) '用户描述：\n$cleanText',
      if ((metadata['recent_operation_ids'] as List).isNotEmpty)
        '最近操作号：${(metadata['recent_operation_ids'] as List).join('、')}',
    ].join('\n');
    final template = buildFaultMarkdown(
      title: '${FeedbackCategories.isFault(cat) ? '用户反馈故障' : '用户反馈'}（$cat）',
      severity: FeedbackCategories.isFault(cat) ? '待分诊' : '建议/意见',
      scope: page.trim().isEmpty ? '待补充' : page.trim(),
      firstVersion: kAppVersion,
      repro: cleanText.isEmpty ? '' : cleanText,
      evidence: evidence,
    );
    return FeedbackEnvelope(
      createdAt: ts,
      category: cat,
      group: group,
      text: cleanText,
      metadata: metadata,
      faultTemplate: template,
    );
  }

  /// 导出文件名：`feedback-<yyyyMMdd_HHmmss>.json`。
  static String fileNameFor(DateTime now) {
    final l = now.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return 'feedback-'
        '${l.year.toString().padLeft(4, '0')}${two(l.month)}${two(l.day)}_'
        '${two(l.hour)}${two(l.minute)}${two(l.second)}.json';
  }

  /// 导出反馈 JSON 到 `LifeOSFeedback/feedback-<ts>.json`（或指定 [directory]）。
  ///
  /// 仅路径解析（默认应用文档目录）是异步的；文件很小，写盘采用同步 IO 以保证
  /// 离线/弱网时导出即时完成且不依赖外部事件循环。
  static Future<File> exportFeedbackFile(
    FeedbackEnvelope envelope, {
    String? directory,
    DateTime? now,
  }) async {
    var dirPath = (directory ?? '').trim();
    if (dirPath.isEmpty) {
      Directory? base;
      try {
        base = await getApplicationDocumentsDirectory();
      } catch (_) {
        base = null;
      }
      base ??= Directory.systemTemp;
      dirPath = '${base.path}${Platform.pathSeparator}LifeOSFeedback';
    }
    final dir = Directory(dirPath);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final sep = Platform.pathSeparator;
    final name = fileNameFor(now ?? envelope.createdAt);
    var file = File('${dir.path}$sep$name');
    if (file.existsSync()) {
      file = File(
        '${dir.path}$sep${name.replaceAll('.json', '_${DateTime.now().millisecondsSinceEpoch}.json')}',
      );
    }
    file.writeAsStringSync(envelope.toPrettyJson(), flush: true);
    return file;
  }
}
