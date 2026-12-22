/// 客户端请求分类与策略（P0-B §4.2）。
///
/// 只做纯计算，不发起任何 I/O，便于单元测试与在 `_request` 中复用。
/// 默认值取自优化总方案第一版试验值：
/// - `diagnostic`：单次尝试，6s；
/// - `read`（GET）：总预算 20s，瞬时错误（网络异常 / 502 / 503 / 504）在剩余预算内
///   重试一次（剩余预算需 ≥ 1.5s）；429 仅在 `Retry-After` 等待能塞进剩余预算时重试；
/// - `write` / `chat` / `payment`：20s，绝不自动重试（写重试由 outbox 负责）；
/// - `fileUpload`：沿用调用方显式超时（默认 20s），不重试；
/// - `ai`：默认 95s，不重试；
/// - `stream`：默认 90s，不重试。
library;

enum ApiRequestKind { read, write, diagnostic, chat, payment, fileUpload, ai, stream }

/// 单类请求的超时 / 重试策略。
class ApiRequestPolicy {
  /// 总预算（包含重试等待与重试本身）。
  final Duration totalBudget;

  /// 单次尝试超时（http 包 `Future.timeout` 的实际值取它与剩余预算的较小者）。
  final Duration connectTimeout;

  /// 首次尝试之外的额外重试次数（read: 1，其余: 0）。
  final int maxRetries;

  /// 是否重试瞬时错误：网络异常 + 502/503/504。
  final bool retryTransient;

  /// 是否按 `Retry-After` 处理 429（仅在等待时间塞得进剩余预算时重试）。
  final bool honorRetryAfter;

  /// 是否上报阶段进度提示（诊断 / 读请求）。
  final bool reportStages;

  /// 请求类别（[ApiRequestPolicy.forRequest] 解析后的最终类别）。
  final ApiRequestKind kind;

  const ApiRequestPolicy({
    required this.kind,
    required this.totalBudget,
    required this.connectTimeout,
    required this.maxRetries,
    required this.retryTransient,
    required this.honorRetryAfter,
    required this.reportStages,
  });

  /// 允许重试前必须保留的最小剩余预算。
  static const Duration minRetryBudget = Duration(milliseconds: 1500);

  static const Duration _shortBudget = Duration(seconds: 6);
  static const Duration _defaultBudget = Duration(seconds: 20);
  static const Duration _aiBudget = Duration(seconds: 95);
  static const Duration _streamBudget = Duration(seconds: 90);

  static ApiRequestPolicy forKind(ApiRequestKind kind) {
    switch (kind) {
      case ApiRequestKind.diagnostic:
        return const ApiRequestPolicy(
          kind: ApiRequestKind.diagnostic,
          totalBudget: _shortBudget,
          connectTimeout: _shortBudget,
          maxRetries: 0,
          retryTransient: false,
          honorRetryAfter: false,
          reportStages: true,
        );
      case ApiRequestKind.read:
        return const ApiRequestPolicy(
          kind: ApiRequestKind.read,
          totalBudget: _defaultBudget,
          connectTimeout: _defaultBudget,
          maxRetries: 1,
          retryTransient: true,
          honorRetryAfter: true,
          reportStages: true,
        );
      case ApiRequestKind.write:
        return const ApiRequestPolicy(
          kind: ApiRequestKind.write,
          totalBudget: _defaultBudget,
          connectTimeout: _defaultBudget,
          maxRetries: 0,
          retryTransient: false,
          honorRetryAfter: false,
          reportStages: false,
        );
      case ApiRequestKind.chat:
        return const ApiRequestPolicy(
          kind: ApiRequestKind.chat,
          totalBudget: _defaultBudget,
          connectTimeout: _defaultBudget,
          maxRetries: 0,
          retryTransient: false,
          honorRetryAfter: false,
          reportStages: false,
        );
      case ApiRequestKind.payment:
        return const ApiRequestPolicy(
          kind: ApiRequestKind.payment,
          totalBudget: _defaultBudget,
          connectTimeout: _defaultBudget,
          maxRetries: 0,
          retryTransient: false,
          honorRetryAfter: false,
          reportStages: false,
        );
      case ApiRequestKind.fileUpload:
        return const ApiRequestPolicy(
          kind: ApiRequestKind.fileUpload,
          totalBudget: _defaultBudget,
          connectTimeout: _defaultBudget,
          maxRetries: 0,
          retryTransient: false,
          honorRetryAfter: false,
          reportStages: false,
        );
      case ApiRequestKind.ai:
        return const ApiRequestPolicy(
          kind: ApiRequestKind.ai,
          totalBudget: _aiBudget,
          connectTimeout: _aiBudget,
          maxRetries: 0,
          retryTransient: false,
          honorRetryAfter: false,
          reportStages: false,
        );
      case ApiRequestKind.stream:
        return const ApiRequestPolicy(
          kind: ApiRequestKind.stream,
          totalBudget: _streamBudget,
          connectTimeout: _streamBudget,
          maxRetries: 0,
          retryTransient: false,
          honorRetryAfter: false,
          reportStages: false,
        );
    }
  }

  /// 解析一次请求的策略。
  ///
  /// [kind] 非空时直接使用该类别；否则用 [classifyRequest] 自动归类。
  /// [explicitTimeout] 非空时视为总预算（仍不改变该类别的重试次数：
  /// 写 / AI / 支付 / 上传始终不重试）。
  static ApiRequestPolicy forRequest({
    required String method,
    required String path,
    ApiRequestKind? kind,
    Duration? explicitTimeout,
  }) {
    final resolved = kind ?? classifyRequest(method, path);
    final base = forKind(resolved);
    if (explicitTimeout == null) return base;
    return ApiRequestPolicy(
      kind: base.kind,
      totalBudget: explicitTimeout,
      connectTimeout: explicitTimeout,
      maxRetries: base.maxRetries,
      retryTransient: base.retryTransient,
      honorRetryAfter: base.honorRetryAfter,
      reportStages: base.reportStages,
    );
  }

  @override
  String toString() =>
      'ApiRequestPolicy(${kind.name}, total=${totalBudget.inMilliseconds}ms, '
      'attempt=${connectTimeout.inMilliseconds}ms, retries=$maxRetries)';
}

/// 自动归类一次请求（纯函数，单元测试直接覆盖）。
///
/// 归类顺序：
/// 1. GET 一律视为 `read`（只读、可安全重试）；
/// 2. 非 GET 按路径匹配：
///    - `/api/payments` 或包含 `payment` → `payment`；
///    - `/api/family/messages`、`/api/chats` → `chat`；
///    - `/api/upload*`、`/api/photos*`、`/api/recognize*`、含 `recognize-image` → `fileUpload`；
///    - `/api/ai/`、`/api/llm/`、`/api/briefings/generate`、`/api/reports/generate`、
///      `/api/summarize` → `ai`；
///    - 其余 → `write`。
ApiRequestKind classifyRequest(String method, String path) {
  final m = method.trim().toUpperCase();
  if (m == 'GET') return ApiRequestKind.read;
  final p = path.split('?').first.toLowerCase();
  if (p.contains('/api/payments') || p.contains('payment')) {
    return ApiRequestKind.payment;
  }
  if (p.contains('/api/family/messages') || p.contains('/api/chats')) {
    return ApiRequestKind.chat;
  }
  if (p.contains('/api/upload') ||
      p.contains('/api/photos') ||
      p.contains('/api/recognize') ||
      p.contains('recognize-image')) {
    return ApiRequestKind.fileUpload;
  }
  if (p.contains('/api/ai/') ||
      p.contains('/api/llm/') ||
      p.contains('/api/briefings/generate') ||
      p.contains('/api/reports/generate') ||
      p.contains('/api/summarize')) {
    return ApiRequestKind.ai;
  }
  return ApiRequestKind.write;
}
