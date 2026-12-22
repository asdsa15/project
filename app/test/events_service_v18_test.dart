// LifeOS v1.9 事件流 EventsService 单测（全 fake http，不依赖真实网络）。
// 覆盖：SSE 帧解析（event/data/id、多行 data、注释心跳 `:hb`、CRLF、非法 JSON 降级）、
// 事件流转发（字段映射）、断线自动重连与指数退避（1x→2x→4x→… 封顶）、
// 心跳超时（僵死连接）重连、dispose 后取消连接且不再重连、非 200 状态重连。
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:lifeos_app/services/events_service.dart';

/// 可编程的假 http.Client：按调用序号返回脚本化响应，并记录每次请求。
class _FakeSseClient extends http.BaseClient {
  _FakeSseClient(this.handler);

  final Future<http.StreamedResponse> Function(
    http.BaseRequest request,
    int callIndex,
  ) handler;

  int sends = 0;
  bool closed = false;
  final List<http.BaseRequest> requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    requests.add(request);
    return handler(request, sends++);
  }

  @override
  void close() {
    closed = true;
  }
}

http.StreamedResponse _sse(Stream<List<int>> body, {int status = 200}) {
  return http.StreamedResponse(
    body,
    status,
    headers: const <String, String>{'content-type': 'text/event-stream'},
  );
}

Future<void> _waitFor(bool Function() cond, {String? reason, int timeoutMs = 3000}) async {
  final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待超时：${reason ?? '条件未满足'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  group('v1.9 SSE 帧解析', () {
    test('SseFrameAccumulator：event/data/id/retry、多行 data、注释心跳与 CRLF', () {
      final acc = SseFrameAccumulator();
      // 注释行与空行不产生帧。
      expect(acc.addLine(': hb'), isNull);
      expect(acc.addLine(': ping'), isNull);
      expect(acc.addLine(''), isNull);
      // 心跳后紧跟的帧不受影响。
      final f1 = acc.addLine('event: family_message');
      expect(f1, isNull);
      expect(acc.addLine('data: {"type":"family_message","resourceId":"m1"}'), isNull);
      final frame = acc.addLine('');
      expect(frame, isNotNull);
      expect(frame!.event, 'family_message');
      expect(frame.data, '{"type":"family_message","resourceId":"m1"}');
      expect(frame.id, isNull);

      // 多行 data 以换行拼接，id 与 retry 保留。
      expect(acc.addLine('id: 42'), isNull);
      expect(acc.addLine('retry: 1500'), isNull);
      expect(acc.addLine('event: task_handoff'), isNull);
      expect(acc.addLine('data: {"type":"task_handoff",'), isNull);
      expect(acc.addLine('data: "resourceId":"h1"}'), isNull);
      final f2 = acc.addLine('');
      expect(f2!.event, 'task_handoff');
      expect(f2.data, '{"type":"task_handoff",\n"resourceId":"h1"}');
      expect(f2.id, '42');
      expect(f2.retryMs, 1500);

      // CRLF 行尾与 BOM 兼容；无 event 字段时以 data 内 type 为准。
      expect(acc.addLine('data: {"type":"reconcile_update"}\r'), isNull);
      final f3 = acc.addLine('');
      expect(f3!.data, '{"type":"reconcile_update"}');
      expect(f3.event, isNull);

      // data 行只写冒号后内容：`data:no-space` 也合法。
      expect(acc.addLine('data:{"type":"permission_bump","version":3}'), isNull);
      final f4 = acc.addLine('');
      expect(f4!.data, '{"type":"permission_bump","version":3}');
      expect(acc.addLine(': trailing comment'), isNull);
      expect(acc.addLine(''), isNull, reason: '纯注释/空行不产生空帧');
    });

    test('LifeOsEvent.fromFrame：type/resourceType/resourceId/version/payload 映射', () {
      const frame = SseEventFrame(
        event: 'family_message',
        id: 'evt-9',
        data: '{"type":"family_message","resourceType":"family_message",'
            '"resourceId":"m-1","version":7,"seq":7,'
            '"action":"linked_update","linked_entity_type":"handoff",'
            '"linked_entity_id":"h-1","linked_status":"accepted","owner_id":"mem2"}',
      );
      final ev = LifeOsEvent.fromFrame(frame);
      expect(ev.type, 'family_message');
      expect(ev.resourceType, 'family_message');
      expect(ev.resourceId, 'm-1');
      expect(ev.version, 7);
      expect(ev.id, 'evt-9');
      expect(ev.payload['action'], 'linked_update');
      expect(ev.payload['linked_status'], 'accepted');
      expect(ev.payload['seq'], 7);
      expect(ev.ownerId, 'mem2');
      expect(ev.linkedEntityType, 'handoff');
      expect(ev.linkedEntityId, 'h-1');
      expect(ev.linkedStatus, 'accepted');

      // 服务端把字段平铺在顶层；帧里没有 JSON type 时退回 event: 名。
      const bare = SseEventFrame(
        event: 'task_handoff',
        data: '{"resourceId":"h-2","version":4,"status":"completed","action":"completed"}',
      );
      final ev2 = LifeOsEvent.fromFrame(bare);
      expect(ev2.type, 'task_handoff');
      expect(ev2.resourceId, 'h-2');
      expect(ev2.version, 4);
      expect(ev2.payload['status'], 'completed');

      // 兼容嵌套 payload 子对象与 resource_id 下划线写法。
      const nested = SseEventFrame(
        event: 'family_message',
        data: '{"type":"family_message","resource_id":"m-3","payload":{"action":"created","seq":9}}',
      );
      final ev3 = LifeOsEvent.fromFrame(nested);
      expect(ev3.resourceId, 'm-3');
      expect(ev3.payload['action'], 'created');
      expect(ev3.payload['seq'], 9);

      // 非法 JSON 降级为 raw，不让整条流崩掉。
      const broken = SseEventFrame(event: 'family_message', data: 'not-json{');
      final ev4 = LifeOsEvent.fromFrame(broken);
      expect(ev4.type, 'family_message');
      expect(ev4.payload['raw'], 'not-json{');
    });
  });

  group('v1.9 EventsService 连接与转发', () {
    test('带 X-API-Key 请求 /api/events/stream，event/data 解析后按序转发', () async {
      final ctrl = StreamController<List<int>>();
      final client = _FakeSseClient((req, i) async => _sse(ctrl.stream));
      final svc = EventsService(
        baseUrl: 'http://lifeos.test:3000/',
        apiKey: 'secret-key',
        httpClient: client,
        heartbeatTimeout: const Duration(seconds: 5),
      );
      addTearDown(() async {
        svc.dispose();
        await ctrl.close();
      });

      final got = <LifeOsEvent>[];
      final sub = svc.events.listen(got.add);
      addTearDown(sub.cancel);

      expect(svc.isConfigured, isTrue);
      svc.start();
      expect(svc.streamUri.toString(), 'http://lifeos.test:3000/api/events/stream');
      expect(svc.connected.value, isFalse);

      await _waitFor(() => client.sends == 1);
      final req = client.requests.single;
      expect(req.method, 'GET');
      expect(req.url.path, '/api/events/stream');
      expect(req.headers['X-API-Key'], 'secret-key');
      expect(req.headers['Accept'], 'text/event-stream');

      await _waitFor(() => svc.connected.value);
      expect(svc.isConnected, isTrue);

      // 服务端首帧：retry + : connected 注释；然后正常帧 + 多行 data + 心跳。
      final text = 'retry: 3000\n'
          ': connected\n'
          '\n'
          'event: family_message\n'
          'data: {"type":"family_message","resourceType":"family_message",'
          '"resourceId":"m1","version":5,"action":"created","seq":5}\n'
          '\n'
          ': ping\n'
          '\n'
          'event: task_handoff\n'
          'data: {"type":"task_handoff","resourceId":"h1",\n'
          'data: "version":2,"status":"accepted","action":"accepted"}\n'
          '\n'
          ': hb\n'
          '\n'
          'data: {"type":"reconcile_update","resourceType":"reconcile","version":3}\n'
          '\n';
      ctrl.add(utf8.encode(text));

      await _waitFor(() => got.length == 3);
      expect(got.map((e) => e.type).toList(),
          ['family_message', 'task_handoff', 'reconcile_update']);
      expect(got[0].resourceId, 'm1');
      expect(got[0].payload['action'], 'created');
      expect(got[0].payload['seq'], 5);
      expect(got[1].resourceId, 'h1');
      expect(got[1].payload['status'], 'accepted');
      expect(got[2].version, 3);
      // 中途到达一行（哪怕是注释）不会断开：仍保持实时状态。
      expect(svc.connected.value, isTrue);
      expect(client.sends, 1);
    });

    test('start 幂等；stop 断开并停止重连；配置为空时 start 不发起请求', () async {
      final ctrl = StreamController<List<int>>();
      final client = _FakeSseClient((req, i) async => _sse(ctrl.stream));
      final svc = EventsService(
        baseUrl: 'http://lifeos.test',
        apiKey: 'k',
        httpClient: client,
        initialReconnectDelay: const Duration(milliseconds: 10),
      );
      addTearDown(() async {
        svc.dispose();
        await ctrl.close();
      });

      svc.start();
      svc.start();
      await _waitFor(() => svc.connected.value);
      expect(client.sends, 1, reason: '重复 start 不应重复建连');

      svc.stop();
      expect(svc.connected.value, isFalse);
      expect(svc.isStarted, isFalse);
      // 关闭底层流后也不应再重连（已 stop）。
      await ctrl.close();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(client.sends, 1);

      final empty = EventsService(baseUrl: '', apiKey: '', httpClient: client);
      addTearDown(empty.dispose);
      expect(empty.isConfigured, isFalse);
      empty.start();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(client.sends, 1);
      expect(empty.connected.value, isFalse);
    });
  });

  group('v1.9 EventsService 重连与退避', () {
    test('非 200 响应触发指数退避重连（间隔逐次翻倍），恢复后转发事件', () async {
      final stamps = <DateTime>[];
      final ctrl = StreamController<List<int>>();
      final client = _FakeSseClient((req, i) async {
        stamps.add(DateTime.now());
        if (i < 3) {
          return http.StreamedResponse(
            Stream<List<int>>.value(utf8.encode('{"error":"busy"}')),
            i == 0 ? 503 : (i == 1 ? 500 : 429),
          );
        }
        return _sse(ctrl.stream);
      });
      final svc = EventsService(
        baseUrl: 'http://lifeos.test',
        apiKey: 'k',
        httpClient: client,
        initialReconnectDelay: const Duration(milliseconds: 60),
        maxReconnectDelay: const Duration(milliseconds: 400),
        heartbeatTimeout: const Duration(seconds: 5),
      );
      addTearDown(() async {
        svc.dispose();
        await ctrl.close();
      });

      final got = <LifeOsEvent>[];
      final sub = svc.events.listen(got.add);
      addTearDown(sub.cancel);

      svc.start();
      await _waitFor(() => client.sends == 4, reason: '应在 3 次失败后第 4 次连上', timeoutMs: 4000);
      final d1 = stamps[1].difference(stamps[0]).inMilliseconds;
      final d2 = stamps[2].difference(stamps[1]).inMilliseconds;
      final d3 = stamps[3].difference(stamps[2]).inMilliseconds;
      // 计时器抖动容忍：≥ 基础间隔，且逐次近似翻倍（至少严格大于前一次的一半以上）。
      expect(d1, greaterThanOrEqualTo(45), reason: '首次重连等待约 60ms，实际 ${d1}ms');
      expect(d2, greaterThanOrEqualTo(100), reason: '第二次约 120ms，实际 ${d2}ms');
      expect(d3, greaterThanOrEqualTo(200), reason: '第三次约 240ms，实际 ${d3}ms');
      expect(d2, greaterThan(d1));
      expect(d3, greaterThan(d2));

      await _waitFor(() => svc.connected.value);
      // 连接成功后退避应重置，便于下次断线快速恢复。
      expect(svc.reconnectAttempt.value, 0);

      ctrl.add(utf8.encode(
          'event: family_message\ndata: {"type":"family_message","resourceId":"m9"}\n\n'));
      await _waitFor(() => got.length == 1);
      expect(got.single.resourceId, 'm9');
    });

    test('流正常关闭（服务端重启）后自动重连并恢复转发', () async {
      final c1 = StreamController<List<int>>();
      final c2 = StreamController<List<int>>();
      final client = _FakeSseClient((req, i) async => _sse(i == 0 ? c1.stream : c2.stream));
      final svc = EventsService(
        baseUrl: 'http://lifeos.test',
        apiKey: 'k',
        httpClient: client,
        initialReconnectDelay: const Duration(milliseconds: 20),
        heartbeatTimeout: const Duration(seconds: 5),
      );
      addTearDown(() async {
        svc.dispose();
        await c1.close();
        await c2.close();
      });

      final got = <LifeOsEvent>[];
      final sub = svc.events.listen(got.add);
      addTearDown(sub.cancel);

      svc.start();
      await _waitFor(() => svc.connected.value);
      c1.add(utf8.encode(
          'event: family_message\ndata: {"resourceId":"m1","type":"family_message"}\n\n'));
      await _waitFor(() => got.length == 1);

      // 服务端关闭连接：状态回到重连中，随后建立第二条连接。
      await c1.close();
      await _waitFor(() => client.sends == 2);
      await _waitFor(() => svc.connected.value);
      c2.add(utf8.encode(
          'event: task_handoff\ndata: {"resourceId":"h1","type":"task_handoff","status":"offered"}\n\n'));
      await _waitFor(() => got.length == 2);
      expect(got[1].type, 'task_handoff');
      expect(got[1].payload['status'], 'offered');
    });

    test('连接超时（send 不返回）按失败处理并重连', () async {
      final ctrl = StreamController<List<int>>();
      final client = _FakeSseClient((req, i) async {
        if (i == 0) {
          return Completer<http.StreamedResponse>().future; // 永不返回
        }
        return _sse(ctrl.stream);
      });
      final svc = EventsService(
        baseUrl: 'http://lifeos.test',
        apiKey: 'k',
        httpClient: client,
        connectTimeout: const Duration(milliseconds: 40),
        initialReconnectDelay: const Duration(milliseconds: 15),
        heartbeatTimeout: const Duration(seconds: 5),
      );
      addTearDown(() async {
        svc.dispose();
        await ctrl.close();
      });

      svc.start();
      await _waitFor(() => client.sends == 2, reason: '连接超时后应发起第二次连接');
      await _waitFor(() => svc.connected.value);
      expect(svc.isConnected, isTrue);
    });
  });

  group('v1.9 EventsService 心跳超时与 dispose', () {
    test('心跳超时（僵死连接）判定断线并重连；收到任意行后重置心跳计时', () async {
      final ctrl = StreamController<List<int>>.broadcast();
      final client = _FakeSseClient((req, i) async => _sse(ctrl.stream));
      final svc = EventsService(
        baseUrl: 'http://lifeos.test',
        apiKey: 'k',
        httpClient: client,
        heartbeatTimeout: const Duration(milliseconds: 120),
        initialReconnectDelay: const Duration(milliseconds: 15),
        maxReconnectDelay: const Duration(milliseconds: 100),
      );
      addTearDown(() async {
        svc.dispose();
        await ctrl.close();
      });

      svc.start();
      await _waitFor(() => svc.connected.value);
      expect(client.sends, 1);

      // 在心跳超时前持续收到注释心跳：不应重连。
      for (var i = 0; i < 4; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        ctrl.add(utf8.encode(': ping\n\n'));
      }
      expect(client.sends, 1, reason: '心跳正常到达时不应触发重连');
      expect(svc.connected.value, isTrue);

      // 停止发心跳：超过 heartbeatTimeout 后判定僵死并重连。
      await _waitFor(() => client.sends == 2, reason: '心跳超时后应重连', timeoutMs: 3000);
      await _waitFor(() => svc.connected.value);
    });

    test('dispose 后取消连接、状态置 false，且绝不会再重连', () async {
      final ctrl = StreamController<List<int>>();
      final client = _FakeSseClient((req, i) async => _sse(ctrl.stream));
      final svc = EventsService(
        baseUrl: 'http://lifeos.test',
        apiKey: 'k',
        httpClient: client,
        heartbeatTimeout: const Duration(milliseconds: 40),
        initialReconnectDelay: const Duration(milliseconds: 10),
      );

      svc.start();
      await _waitFor(() => svc.connected.value);
      expect(client.sends, 1);

      svc.dispose();
      expect(svc.connected.value, isFalse);
      expect(svc.isStarted, isFalse);
      // dispose 后即使底层流还有数据/关闭/心跳到期，也不再重连或转发。
      if (!ctrl.isClosed) {
        ctrl.add(utf8.encode('event: family_message\ndata: {"type":"family_message"}\n\n'));
      }
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(client.sends, 1, reason: 'dispose 之后不允许任何重连');
      expect(svc.connected.value, isFalse);
      // 重复 dispose / start 安全。
      svc.dispose();
      svc.start();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(client.sends, 1, reason: 'dispose 之后 start 也不应复活');
      await ctrl.close();
    });

    test('dispose 发生在连接进行中（send 未返回）时，迟到响应被丢弃不重连', () async {
      final compat = Completer<http.StreamedResponse>();
      final client = _FakeSseClient((req, i) async => compat.future);
      final svc = EventsService(
        baseUrl: 'http://lifeos.test',
        apiKey: 'k',
        httpClient: client,
      );
      svc.start();
      await _waitFor(() => client.sends == 1);
      svc.dispose();
      // 迟到的 200 响应：应被丢弃，不置 connected、不重连。
      final ctrl = StreamController<List<int>>();
      compat.complete(_sse(ctrl.stream));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(svc.connected.value, isFalse);
      expect(client.sends, 1);
      await ctrl.close();
    });
  });
}
