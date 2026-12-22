// v1.8 报告流式生成 SSE 客户端（方案 §3.2 / T18）。
//
// 服务端 `POST /api/reports/generate-stream` 以 SSE 下发：
//   event: facts  data: {"type":"facts", facts, key_numbers_items, anomalies_drilldowns, ...}
//   event: delta  data: {"type":"delta", section, section_title, text, index}
//   event: done   data: {"type":"done", snapshot, report, ...}
//   event: error  data: {"type":"error", code, message}
// 客户端按 `data:` 行解析（忽略注释心跳 / 非 JSON 行 / [DONE]）。
// 非 2xx（如 404 旧服务端）抛出 [ReportStreamException]，调用方回退旧 `generate`。
// 流内 `error` 事件：作为最后一个事件 `type=error` 发出后流正常结束（不在此后 throw，见 streamGenerate 内注释）；
// 调用方看到 isError 事件应视为失败（ReportDetailPage 会记录并在流结束后抛出/回退 `service.generate`）。

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// 报告流式事件（[type] 取服务端 JSON 内的 `type`，缺失时取 SSE `event:` 行）。
class ReportStreamEvent {
  final String type;
  final Map<String, dynamic> data;

  const ReportStreamEvent({required this.type, required this.data});

  bool get isFacts => type == 'facts';
  bool get isDelta => type == 'delta';
  bool get isDone => type == 'done';
  bool get isError => type == 'error';

  /// facts 事件里的关键数字条目（label/value）。
  List<({String label, String value})> get keyNumbers {
    final out = <({String label, String value})>[];
    final items = data['key_numbers_items'];
    if (items is List) {
      for (final raw in items) {
        if (raw is Map) {
          final label = (raw['label'] ?? '').toString().trim();
          final value = (raw['value'] ?? '').toString().trim();
          if (label.isNotEmpty || value.isNotEmpty) out.add((label: label, value: value));
        } else if (raw != null) {
          final text = raw.toString().trim();
          if (text.isNotEmpty) out.add((label: '', value: text));
        }
      }
    }
    if (out.isEmpty) {
      final line = (data['key_numbers'] ?? '').toString().trim();
      if (line.isNotEmpty) out.add((label: '', value: line));
    }
    return out;
  }

  @override
  String toString() => 'ReportStreamEvent($type)';
}

/// 流式生成失败（非 2xx / 流内 error 事件 / 超时）。
class ReportStreamException implements Exception {
  final String message;
  final int? statusCode;
  final String? code;

  const ReportStreamException(this.message, {this.statusCode, this.code});

  @override
  String toString() => statusCode != null ? 'HTTP $statusCode: $message' : message;
}

/// 报告流式生成客户端。可注入 [client]（单测用 `MockClient.streaming`）。
class ReportStreamService {
  final String baseUrl;
  final String apiKey;

  /// 连接超时（等待响应头）。
  final Duration connectTimeout;

  /// 流空闲超时（两行数据之间的最大间隔；服务端有 `: ping` 心跳）。
  final Duration idleTimeout;

  final http.Client? _client;

  ReportStreamService({
    required this.baseUrl,
    required this.apiKey,
    http.Client? client,
    this.connectTimeout = const Duration(seconds: 90),
    this.idleTimeout = const Duration(seconds: 90),
  }) : _client = client;

  String get _cleanBase => baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        'Accept': 'text/event-stream',
        if (apiKey.trim().isNotEmpty) 'X-API-Key': apiKey.trim(),
      };

  /// 发起流式生成，逐条发出 [ReportStreamEvent]。
  ///
  /// - 非 2xx：读取响应体（message/error）后以 [ReportStreamException] 错误终止流；
  /// - 流内 `error` 事件：发出该事件（`isError == true`，data 带 code/message）后立即结束流；
  ///   调用方应以 isError 事件为准视为失败并回退 `service.generate`；
  /// - 流内 `done` 事件：发出后立即结束流（done 即终止信号，服务端随后也会 end()）；
  /// - 连接/空闲超时：以 [ReportStreamException] 错误终止流；调用方统一 catch 后回退 `service.generate`。
  ///
  /// 实现说明：这里刻意不用 `async*` + `await for` + `yield`。实测在 flutter_test 的 FakeAsync 下，
  /// `async*` 生成器在 `yield` 之后遇到 return / throw 时，收尾的 onDone / onError 不会传达给消费者，
  /// 页面会永远卡在等待下一个事件（真实运行时无此问题，但测试与运行时行为应一致）。
  /// 改为同步 StreamController：事件、错误、done 都由上游回调立即透传给订阅方，两种环境行为一致。
  Stream<ReportStreamEvent> streamGenerate({
    required String type,
    String? date,
    String? period,
    bool force = true,
    bool skipLlm = false,
  }) {
    final owned = _client == null ? http.Client() : null;
    final transport = _client ?? owned!;
    StreamSubscription<String>? lineSub;
    var finished = false;

    late final StreamController<ReportStreamEvent> controller;

    void cleanup() {
      final sub = lineSub;
      lineSub = null;
      sub?.cancel();
      owned?.close();
    }

    void finish() {
      if (finished) return;
      finished = true;
      cleanup();
      if (!controller.isClosed) controller.close();
    }

    void fail(Object error, [StackTrace? stackTrace]) {
      if (finished) return;
      finished = true;
      cleanup();
      if (!controller.isClosed) {
        controller.addError(error, stackTrace);
        controller.close();
      }
    }

    void handleEvent(ReportStreamEvent ev) {
      if (finished) return;
      controller.add(ev);
      // error / done 是终止事件：服务端发完即 end()（见 server/src/routes/reports.ts），这里立即收流。
      if (ev.isError || ev.isDone) finish();
    }

    controller = StreamController<ReportStreamEvent>(
      sync: true,
      onListen: () {
        () async {
          try {
            final uri = Uri.parse('$_cleanBase/api/reports/generate-stream');
            final req = http.Request('POST', uri)
              ..headers.addAll(_headers)
              ..body = jsonEncode(<String, dynamic>{
                'type': type,
                if (date != null && date.isNotEmpty) 'date': date,
                if (period != null && period.isNotEmpty) 'period': period,
                'force': force,
                if (skipLlm) 'skip_llm': true,
              });

            http.StreamedResponse resp;
            try {
              resp = await transport.send(req).timeout(connectTimeout);
            } on TimeoutException {
              fail(const ReportStreamException('流式生成连接超时'));
              return;
            } catch (e) {
              if (e is ReportStreamException) {
                fail(e);
              } else {
                fail(ReportStreamException('流式生成请求失败：${_shortMessage(e)}'));
              }
              return;
            }

            if (finished) {
              // 订阅方已取消：丢弃响应体，避免悬挂连接。
              try {
                await resp.stream.drain<void>();
              } catch (_) {}
              return;
            }

            if (resp.statusCode < 200 || resp.statusCode >= 300) {
              String raw = '';
              try {
                raw = await resp.stream.bytesToString().timeout(const Duration(seconds: 10));
              } catch (_) {
                raw = '';
              }
              String msg = '流式生成失败（HTTP ${resp.statusCode}）';
              String? code;
              try {
                final decoded = jsonDecode(raw);
                if (decoded is Map) {
                  final m = decoded['message'] ?? decoded['error'];
                  if (m != null && m.toString().trim().isNotEmpty) msg = m.toString().trim();
                  final err = decoded['error'];
                  if (err is String && err.trim().isNotEmpty) code = err.trim();
                }
              } catch (_) {
                if (raw.trim().isNotEmpty) {
                  final text = raw.trim();
                  msg = text.length > 200 ? text.substring(0, 200) : text;
                }
              }
              fail(ReportStreamException(msg, statusCode: resp.statusCode, code: code));
              return;
            }

            String? pendingEvent;
            // 不用 `Stream.timeout`：它在部分环境（如 flutter_test 的 FakeAsync）下源码流 onDone 后不再向下游转发 done，
            // 会让调用方在收到 done 后一直等不到流结束。这里用显式 Timer 实现空闲超时，done/error 正常透传。
            final lines = _withIdleTimeout(resp.stream, idleTimeout)
                .transform(utf8.decoder)
                .transform(const LineSplitter());

            lineSub = lines.listen(
              (line) {
                if (finished) return;
                final trimmed = line.trim();
                if (trimmed.isEmpty) {
                  pendingEvent = null;
                  return;
                }
                if (trimmed.startsWith(':')) return; // SSE 注释 / 心跳
                if (trimmed.startsWith('event:')) {
                  pendingEvent = trimmed.substring(6).trim();
                  return;
                }
                if (!trimmed.startsWith('data:')) return;
                final payload = trimmed.substring(5).trim();
                if (payload.isEmpty || payload == '[DONE]') return;
                Map<String, dynamic> data;
                try {
                  final decoded = jsonDecode(payload);
                  if (decoded is! Map) return;
                  data = Map<String, dynamic>.from(decoded);
                } catch (_) {
                  return; // 忽略非 JSON 心跳 / 脏行
                }
                final rawType = data['type'];
                final String? pending = pendingEvent;
                final type = (rawType is String && rawType.trim().isNotEmpty)
                    ? rawType.trim()
                    : (pending != null && pending.isNotEmpty ? pending : 'unknown');
                handleEvent(ReportStreamEvent(type: type, data: data));
              },
              onError: (Object e, StackTrace st) {
                if (e is ReportStreamException) {
                  fail(e, st);
                } else {
                  fail(ReportStreamException('流式生成读取失败：${_shortMessage(e)}'), st);
                }
              },
              onDone: finish,
              cancelOnError: true,
            );
          } on ReportStreamException catch (e) {
            fail(e);
          } catch (e) {
            fail(ReportStreamException('流式生成请求失败：${_shortMessage(e)}'));
          }
        }();
      },
      onCancel: () {
        // 订阅方取消（含 await for 提前退出）：停止读流并关闭自有 client，不 await 上游 cancel。
        finished = true;
        cleanup();
      },
    );
    return controller.stream;
  }

  /// 给字节流加「空闲超时」：每收到一块数据重新计时；超时后取消上游并向监听方发出
  /// [ReportStreamException]（消息「流式生成读取超时」）。上游 done/error 原样透传。
  static Stream<List<int>> _withIdleTimeout(Stream<List<int>> source, Duration idle) {
    late StreamController<List<int>> controller;
    StreamSubscription<List<int>>? sub;
    Timer? timer;

    void arm() {
      timer?.cancel();
      timer = Timer(idle, () {
        timer = null;
        final s = sub;
        sub = null;
        s?.cancel();
        if (!controller.isClosed) {
          controller.addError(const ReportStreamException('流式生成读取超时'));
          controller.close();
        }
      });
    }

    // sync: true 必需：若用异步控制器，在上游 onDone 里调用 close() 时，部分环境（flutter_test 的 FakeAsync）
    // 不会把 done 继续转发给下游，调用方会永远等不到流结束。同步控制器会把 done 立即透传。
    controller = StreamController<List<int>>(
      sync: true,
      onListen: () {
        arm();
        sub = source.listen(
          (chunk) {
            arm();
            if (!controller.isClosed) controller.add(chunk);
          },
          onError: (Object e, StackTrace st) {
            timer?.cancel();
            timer = null;
            if (!controller.isClosed) controller.addError(e, st);
          },
          onDone: () {
            timer?.cancel();
            timer = null;
            if (!controller.isClosed) controller.close();
          },
        );
      },
      // 注意：这里刻意不提供 onPause/onResume/onCancel：
      // 实测在 flutter_test 的 FakeAsync 下，async* 生成器结束时会 cancel 自己的 await-for 订阅，
      // 如果代理的 onCancel 返回 await 上游 cancel 的 Future，生成器会停在收尾阶段，外层永远收不到 onDone。
      // 上游取消交给「超时」分支显式 sub?.cancel() 处理即可。
    );
    return controller.stream;
  }
}

String _shortMessage(Object e) {
  var s = e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '').trim();
  if (s.length > 120) s = '${s.substring(0, 120)}…';
  return s;
}
