import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// LifeOS v1.9 实时事件（对应服务端 `GET /api/events/stream` 的一帧 SSE）。
///
/// 服务端 `server/src/routes/events.ts` 发送形如：
/// ```
/// event: family_message
/// data: {"type":"family_message","resourceType":"family_message","resourceId":"…","version":12,"action":"created","seq":12,…}
///
/// ```
/// 事件只携带类型 / 资源版本 / ID 与白名单标量（`action, seq, linked_entity_type,
/// linked_entity_id, linked_status, resource, status, handoff_status, owner_id,
/// reply_to_id, mentions, is_pinned` 等），不携带消息正文。
class LifeOsEvent {
  const LifeOsEvent({
    required this.type,
    this.resourceType,
    this.resourceId,
    this.version,
    this.payload = const <String, dynamic>{},
    this.id,
    this.receivedAt,
  });

  /// 事件类型：`family_message` / `task_handoff` / `reconcile_update` / `permission_bump` 等。
  final String type;
  final String? resourceType;
  final String? resourceId;
  final int? version;

  /// 事件负载（服务端把白名单字段平铺在 JSON 顶层；此处做兼容：有 `payload` 子对象时取子对象）。
  final Map<String, dynamic> payload;

  /// SSE 帧的 `id:` 字段（服务端当前不发，保留以兼容）。
  final String? id;
  final DateTime? receivedAt;

  String? get action => payload['action']?.toString();

  int? get seq => _asInt(payload['seq']);

  String? get ownerId => payload['owner_id']?.toString();

  String? get linkedEntityType => payload['linked_entity_type']?.toString();

  String? get linkedEntityId => payload['linked_entity_id']?.toString();

  String? get linkedStatus => payload['linked_status']?.toString();

  /// 从解析好的一帧 SSE 构造事件。
  factory LifeOsEvent.fromFrame(SseEventFrame frame, {DateTime? receivedAt}) {
    var json = const <String, dynamic>{};
    final raw = frame.data.trim();
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          json = decoded.map((k, v) => MapEntry(k.toString(), v));
        }
      } catch (_) {
        json = <String, dynamic>{'raw': raw};
      }
    }
    final frameEvent = frame.event?.trim();
    final jsonType = json['type']?.toString();
    final String type;
    if (jsonType != null && jsonType.isNotEmpty) {
      type = jsonType;
    } else if (frameEvent != null && frameEvent.isNotEmpty && frameEvent != 'message') {
      type = frameEvent;
    } else {
      type = frameEvent?.isNotEmpty == true ? frameEvent! : 'message';
    }
    final rawPayload = json['payload'];
    final payload = rawPayload is Map
        ? rawPayload.map((k, v) => MapEntry(k.toString(), v))
        : json;
    final rid = json['resourceId'] ?? json['resource_id'];
    return LifeOsEvent(
      type: type,
      resourceType: (json['resourceType'] ?? json['resource_type'])?.toString(),
      resourceId: rid?.toString(),
      version: _asInt(json['version']),
      payload: payload,
      id: frame.id,
      receivedAt: receivedAt ?? DateTime.now(),
    );
  }

  @override
  String toString() => 'LifeOsEvent($type, resourceType: $resourceType, resourceId: $resourceId, version: $version, payload: $payload)';
}

/// 一帧 SSE（按空行分隔）。
class SseEventFrame {
  const SseEventFrame({this.event, required this.data, this.id, this.retryMs});
  final String? event;
  final String data;
  final String? id;
  final int? retryMs;
}

/// 逐行累积 SSE 字段，遇到空行时产出一帧。
///
/// - `: 注释`（含服务端 25s 心跳 `: ping` / 连接注释 `: connected`）直接忽略；
/// - 多行 `data:` 以 `\n` 连接（符合 SSE 规范）；
/// - `id:` / `retry:` / 未知字段按规范处理（未知字段忽略）；
/// - 没有 `data:` 的帧不产出事件。
class SseFrameAccumulator {
  String? _event;
  final List<String> _data = <String>[];
  String? _id;
  int? _retryMs;

  /// 喂入一行（不含行尾换行符）。返回非 null 表示该行是空行且产出了一帧。
  SseEventFrame? addLine(String rawLine) {
    // 兼容 CRLF：去掉行尾的 \r（Stream 的 LineSplitter 已处理，直接喂入时需要）。
    final line = rawLine.endsWith('\r')
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    if (line.isEmpty) return _flush();
    if (line.startsWith(':')) return null;
    final idx = line.indexOf(':');
    final String field;
    String value;
    if (idx < 0) {
      field = line;
      value = '';
    } else {
      field = line.substring(0, idx);
      value = line.substring(idx + 1);
      if (value.startsWith(' ')) value = value.substring(1);
    }
    switch (field) {
      case 'event':
        _event = value;
        break;
      case 'data':
        _data.add(value);
        break;
      case 'id':
        if (!value.contains('\u0000')) _id = value;
        break;
      case 'retry':
        final ms = int.tryParse(value.trim());
        if (ms != null && ms >= 0) _retryMs = ms;
        break;
      default:
        break;
    }
    return null;
  }

  SseEventFrame? _flush() {
    final event = _event;
    final id = _id;
    final retry = _retryMs;
    _event = null;
    _id = null;
    _retryMs = null;
    if (_data.isEmpty) return null;
    final data = _data.join('\n');
    _data.clear();
    return SseEventFrame(event: event, data: data, id: id, retryMs: retry);
  }

  void reset() {
    _event = null;
    _data.clear();
    _id = null;
    _retryMs = null;
  }
}

/// App 端实时事件客户端（v1.9 C4）。
///
/// 使用 `http.Client.send(http.Request('GET', …/api/events/stream))` 读取 SSE 长连接，
/// 请求头带 `X-API-Key`（与其它接口同一鉴权）。特性：
/// - 解析 `event:` / `data:` / `id:`，兼容多行 data、注释心跳 `: ping`（服务端 25s 一次）；
/// - 连接（响应头）超时 [connectTimeout] 与心跳超时 [heartbeatTimeout] 检测；
/// - 断线 / 非 200 / 出错后自动重连：指数退避 `initialReconnectDelay`(1s) → 2s → 4s … ≤ [maxReconnectDelay](30s)，
///   成功连上后重置退避；
/// - [dispose] 后取消所有定时器与在途订阅，且绝不再重连；
/// - 支持注入 [httpClient] 做单测；连接状态通过 [connected]（true=实时，false=重连中/未连接）
///   与 [reconnectAttempt] 暴露给 UI。
///
/// 注意：服务端首帧会下发 `retry: 3000`，本客户端按实现约定固定使用自己的指数退避序列
/// （1s 起），只把 `retry` 字段解析保留在帧里，不覆盖退避策略。
class EventsService {
  EventsService({
    String baseUrl = '',
    String apiKey = '',
    http.Client? httpClient,
    this.connectTimeout = const Duration(seconds: 10),
    this.heartbeatTimeout = const Duration(seconds: 50),
    this.initialReconnectDelay = const Duration(seconds: 1),
    this.maxReconnectDelay = const Duration(seconds: 30),
    this.reconnectJitterFraction = 0.2,
    Random? random,
  })  : _baseUrl = baseUrl.trim(),
        _apiKey = apiKey.trim(),
        _ownsHttpClient = httpClient == null,
        _random = random ?? Random(),
        _http = httpClient ?? http.Client();

  static const String streamPath = '/api/events/stream';

  String _baseUrl;
  String _apiKey;
  final http.Client _http;
  final bool _ownsHttpClient;

  /// 等待响应头的超时；超时视为连接失败并进入重连退避。
  final Duration connectTimeout;

  /// 心跳（任意一行，含 `: ping` 注释）超过该时长未到达即判定连接僵死并重连。
  /// 服务端 25s 一次心跳，默认 50s 容忍一次丢失。
  final Duration heartbeatTimeout;

  /// 首次重连等待（之后每次翻倍）。
  final Duration initialReconnectDelay;

  /// 重连等待上限。
  final Duration maxReconnectDelay;

  /// 退避随机抖动比例（0.2 表示在基础退避的 80%–120% 间随机），避免多端重连风暴。
  final double reconnectJitterFraction;

  final Random _random;

  final StreamController<LifeOsEvent> _controller =
      StreamController<LifeOsEvent>.broadcast();

  /// 连接状态：true = SSE 已连上（实时）；false = 未连接 / 重连中。
  final ValueNotifier<bool> connected = ValueNotifier<bool>(false);

  /// 连续重连次数（连上后清零），UI 可据此显示「重连中（第 N 次）」。
  final ValueNotifier<int> reconnectAttempt = ValueNotifier<int>(0);

  bool _started = false;
  bool _disposed = false;
  int _generation = 0;
  Duration _backoff = Duration.zero;
  int _attempt = 0;
  String? _lastError;
  DateTime? _connectedAt;

  StreamSubscription<String>? _lineSub;
  Timer? _reconnectTimer;
  Timer? _heartbeatTimer;

  /// 事件广播流；页面/AppState 订阅它做增量刷新。
  Stream<LifeOsEvent> get events => _controller.stream;

  bool get isConfigured => _baseUrl.isNotEmpty && _apiKey.isNotEmpty;

  bool get isStarted => _started;

  bool get isConnected => connected.value;

  String? get lastError => _lastError;

  DateTime? get connectedAt => _connectedAt;

  Uri get streamUri {
    final base = _baseUrl.replaceAll(RegExp(r'/+$'), '');
    return Uri.parse('$base$streamPath');
  }

  /// 启动长连接（幂等；未配置 baseUrl/apiKey 时保持空闲，等待 [updateConfig]）。
  void start() {
    if (_disposed || _started) return;
    if (!isConfigured) return;
    _started = true;
    _backoff = initialReconnectDelay;
    _attempt = 0;
    reconnectAttempt.value = 0;
    unawaited(_connect());
  }

  /// 停止连接但可再次 [start]；不会触发自动重连。
  void stop() {
    _started = false;
    _teardown();
  }

  /// 更新服务器地址 / API Key；变化时重建连接，清空时停止。
  void updateConfig({required String baseUrl, required String apiKey}) {
    if (_disposed) return;
    final nextBase = baseUrl.trim();
    final nextKey = apiKey.trim();
    final changed = nextBase != _baseUrl || nextKey != _apiKey;
    _baseUrl = nextBase;
    _apiKey = nextKey;
    if (!changed) {
      if (isConfigured && !_started) start();
      return;
    }
    _started = false;
    _teardown();
    if (!isConfigured) return;
    start();
  }

  /// 释放：取消在途连接与全部定时器；之后不会再重连。
  void dispose() {
    if (_disposed) return;
    // 先复位连接态（_teardown 里的 _setConnected 在 _disposed 之后会被跳过）。
    if (connected.value) connected.value = false;
    _disposed = true;
    _started = false;
    _teardown();
    connected.dispose();
    reconnectAttempt.dispose();
    unawaited(_controller.close());
    if (_ownsHttpClient) {
      try {
        _http.close();
      } catch (_) {}
    }
  }

  void _teardown() {
    _generation++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    final sub = _lineSub;
    _lineSub = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }
    _setConnected(false);
  }

  bool _isCurrent(int gen) => !_disposed && _started && gen == _generation;

  void _setConnected(bool value) {
    if (_disposed) return;
    if (connected.value != value) connected.value = value;
  }

  Future<void> _connect() async {
    if (_disposed || !_started) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    final gen = ++_generation;
    _setConnected(false);

    final request = http.Request('GET', streamUri);
    request.headers.addAll(<String, String>{
      'Accept': 'text/event-stream',
      'Cache-Control': 'no-cache',
      'Connection': 'keep-alive',
      if (_apiKey.isNotEmpty) 'X-API-Key': _apiKey,
    });

    final sendFuture = _http.send(request);
    http.StreamedResponse? response;
    try {
      response = await sendFuture.timeout(connectTimeout);
    } on TimeoutException {
      _lastError = 'connect_timeout';
      // 超时后迟到的响应要主动丢弃，避免泄漏连接。
      unawaited(sendFuture.then<void>((late) {
        late.stream.listen((_) {}).cancel();
      }, onError: (Object _) {}));
    } catch (e) {
      _lastError = e.toString();
    }

    if (response == null) {
      if (!_isCurrent(gen)) return;
      _scheduleReconnect(gen);
      return;
    }
    if (!_isCurrent(gen)) {
      unawaited(response.stream.listen((_) {}).cancel());
      return;
    }
    if (response.statusCode != 200) {
      _lastError = 'http_${response.statusCode}';
      unawaited(response.stream.listen((_) {}).cancel());
      _scheduleReconnect(gen);
      return;
    }
    _lastError = null;
    _attempt = 0;
    reconnectAttempt.value = 0;
    _backoff = initialReconnectDelay;
    _connectedAt = DateTime.now();
    _setConnected(true);

    final accumulator = SseFrameAccumulator();
    _armHeartbeat(gen);

    final lines = response.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    _lineSub = lines.listen(
      (line) {
        if (!_isCurrent(gen)) return;
        // 任意一行（包括 `: ping` 心跳注释）都算连接存活证据。
        _armHeartbeat(gen);
        final frame = accumulator.addLine(line);
        if (frame == null) return;
        if (_disposed || _controller.isClosed) return;
        try {
          _controller.add(LifeOsEvent.fromFrame(frame, receivedAt: DateTime.now()));
        } catch (e) {
          debugPrint('EventsService 解析事件失败：$e');
        }
      },
      onError: (Object error) {
        if (!_isCurrent(gen)) return;
        _lastError = error.toString();
        _dropConnection(gen);
      },
      onDone: () {
        if (!_isCurrent(gen)) return;
        _lastError ??= 'stream_closed';
        _dropConnection(gen);
      },
      cancelOnError: false,
    );
  }

  void _armHeartbeat(int gen) {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer(heartbeatTimeout, () {
      if (!_isCurrent(gen)) return;
      _lastError = 'heartbeat_timeout';
      _dropConnection(gen);
    });
  }

  void _dropConnection(int gen) {
    if (gen != _generation) return;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    final sub = _lineSub;
    _lineSub = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }
    _setConnected(false);
    _scheduleReconnect(gen);
  }

  void _scheduleReconnect(int gen) {
    if (_disposed || !_started || gen != _generation) return;
    _reconnectTimer?.cancel();
    final base = _backoff;
    final delay = applyReconnectJitter(
      base,
      jitterFraction: reconnectJitterFraction,
      roll: _random.nextDouble(),
    );
    final doubled = _backoff * 2;
    _backoff = doubled > maxReconnectDelay ? maxReconnectDelay : doubled;
    _attempt += 1;
    reconnectAttempt.value = _attempt;
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (_disposed || !_started) return;
      unawaited(_connect());
    });
  }
}

/// 给重连退避加上随机抖动：`base * (1 ± jitterFraction)`，结果不小于 0。
Duration applyReconnectJitter(
  Duration base, {
  double jitterFraction = 0.2,
  required double roll,
}) {
  final clampedFraction = jitterFraction.clamp(0.0, 1.0).toDouble();
  final clampedRoll = roll.clamp(0.0, 1.0).toDouble();
  final factor = 1 + clampedFraction * (2 * clampedRoll - 1);
  final micros = (base.inMicroseconds * factor).round();
  return Duration(microseconds: micros < 0 ? 0 : micros);
}

int? _asInt(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value.toString());
}
