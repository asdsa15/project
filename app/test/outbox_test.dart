import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/outbox.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late SharedPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  List<Map<String, dynamic>> stored() {
    final raw = prefs.getString(kOutboxPrefsKey);
    if (raw == null || raw.isEmpty) return <Map<String, dynamic>>[];
    return (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
  }

  test('enqueue 持久化 upsert/delete 到 outbox_v1 并可重新载入', () async {
    final outbox = await OutboxService.load(prefs);
    expect(outbox.entries, isEmpty);
    expect(outbox.pendingCount, 0);
    expect(outbox.failedCount, 0);

    await outbox.enqueueUpsert('todos', 't1', {'title': '买牛奶'});
    await outbox.enqueueDelete('todos', 't2');

    expect(outbox.pendingCount, 2);
    expect(outbox.failedCount, 0);
    final raw = stored();
    expect(raw, hasLength(2));
    expect(raw[0]['op'], 'upsert');
    expect(raw[0]['resource'], 'todos');
    expect(raw[0]['id'], 't1');
    expect((raw[0]['payload'] as Map)['title'], '买牛奶');
    expect((raw[0]['payload'] as Map)['id'], 't1');
    expect(raw[0]['status'], 'pending');
    expect(raw[1]['op'], 'delete');
    expect(raw[1]['id'], 't2');
    expect((raw[1]['payload'] as Map)['id'], 't2');

    // 重新载入（模拟 App 重启）：记录、负载、顺序都保持。
    final reloaded = await OutboxService.load(prefs);
    expect(reloaded.entries, hasLength(2));
    expect(reloaded.entries[0].isDelete, isFalse);
    expect(reloaded.entries[0].payload['title'], '买牛奶');
    expect(reloaded.entries[1].isDelete, isTrue);
    expect(reloaded.entries[1].id, 't2');
    expect(reloaded.pendingCount, 2);
  });

  test('损坏或字段非法的 outbox_v1 被安全忽略', () async {
    SharedPreferences.setMockInitialValues({'outbox_v1': '{not-json'});
    prefs = await SharedPreferences.getInstance();
    var outbox = await OutboxService.load(prefs);
    expect(outbox.entries, isEmpty);

    SharedPreferences.setMockInitialValues({
      'outbox_v1': jsonEncode([
        {'op': 'bogus', 'resource': 'todos', 'id': 'x'},
        'not-a-map',
        {
          'op': 'upsert',
          'resource': 'todos',
          'id': 'ok',
          'payload': {'title': 'ok'},
        },
        {'op': 'delete', 'resource': '', 'id': 'y'},
      ]),
    });
    prefs = await SharedPreferences.getInstance();
    outbox = await OutboxService.load(prefs);
    expect(outbox.entries, hasLength(1));
    expect(outbox.entries.single.id, 'ok');
    expect(outbox.entries.single.payload['title'], 'ok');
  });

  test('flush 成功按 FIFO 发送、出队并持久化空队列', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 't1', {'title': 'a'});
    await outbox.enqueueDelete('todos', 't2');

    final sent = <String>[];
    final result = await outbox.flush(
      send: (entry) async {
        expect(outbox.isFlushing, isTrue);
        sent.add('${entry.op}:${entry.resource}/${entry.id}');
        return <String, dynamic>{'ok': true};
      },
    );

    expect(sent, ['upsert:todos/t1', 'delete:todos/t2']);
    expect(result.succeeded, 2);
    expect(result.conflicts, 0);
    expect(result.failed, 0);
    expect(result.retryable, 0);
    expect(result.delivered, 2);
    expect(result.pendingRemaining, 0);
    expect(result.failedRemaining, 0);
    expect(outbox.entries, isEmpty);
    expect(outbox.isFlushing, isFalse);
    expect(stored(), isEmpty);
  });

  test('4xx 标记 failed 并保留 payload；自动 flush 跳过；手动 retryFailed 后重发', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 'bad', {'title': 'x'});
    await outbox.enqueueUpsert('todos', 'good', {'title': 'y'});

    var calls = 0;
    final r1 = await outbox.flush(
      send: (entry) async {
        calls++;
        if (entry.id == 'bad') throw ApiException(400, 'bad request');
        return <String, dynamic>{'ok': true};
      },
    );
    expect(calls, 2);
    expect(r1.succeeded, 1);
    expect(r1.failed, 1);
    expect(r1.pendingRemaining, 0);
    expect(r1.failedRemaining, 1);
    expect(outbox.entries, hasLength(1));
    final failed = outbox.entries.single;
    expect(failed.id, 'bad');
    expect(failed.status, OutboxEntry.statusFailed);
    expect(failed.isFailed, isTrue);
    expect(failed.attempts, 1);
    expect(failed.lastError, contains('bad request'));
    expect(failed.payload['title'], 'x');
    expect(outbox.pendingCount, 0);
    expect(outbox.failedCount, 1);
    // 落盘状态同样是 failed，重启后不会自动重发。
    final persisted = stored();
    expect(persisted, hasLength(1));
    expect(persisted.single['status'], 'failed');
    expect(persisted.single['attempts'], 1);
    expect((persisted.single['payload'] as Map)['title'], 'x');

    // 自动 flush（不 retryFailed）：failed 记录被跳过，不产生任何调用。
    calls = 0;
    final r2 = await outbox.flush(
      send: (entry) async {
        calls++;
        return <String, dynamic>{'ok': true};
      },
    );
    expect(calls, 0);
    expect(r2.isEmpty, isTrue);
    expect(r2.failedRemaining, 1);
    expect(outbox.entries, hasLength(1));

    // 手动重试：failed → pending，再次发送成功后出队。
    await outbox.retryFailed();
    expect(outbox.entries.single.status, OutboxEntry.statusPending);
    expect(outbox.entries.single.lastError, isNull);
    expect(outbox.pendingCount, 1);
    final r3 = await outbox.flush(
      send: (entry) async {
        calls++;
        expect(entry.attempts, 2);
        return <String, dynamic>{'ok': true};
      },
    );
    expect(calls, 1);
    expect(r3.succeeded, 1);
    expect(outbox.entries, isEmpty);
    expect(stored(), isEmpty);
  });

  test('5xx 与网络异常保持 pending、attempts 累加、lastError 记录，下次成功出队', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 't1', {'title': 'a'});

    final r1 = await outbox.flush(
      send: (entry) async => throw ApiException(503, 'unavailable'),
    );
    expect(r1.retryable, 1);
    expect(r1.failed, 0);
    expect(r1.pendingRemaining, 1);
    var entry = outbox.entries.single;
    expect(entry.status, OutboxEntry.statusPending);
    expect(entry.attempts, 1);
    expect(entry.lastError, contains('503'));

    final r2 = await outbox.flush(
      send: (entry) async => throw Exception('network down'),
    );
    expect(r2.retryable, 1);
    entry = outbox.entries.single;
    expect(entry.status, OutboxEntry.statusPending);
    expect(entry.attempts, 2);
    expect(entry.lastError, contains('network down'));
    expect(stored().single['status'], 'pending');

    final r3 = await outbox.flush(
      send: (entry) async {
        expect(entry.attempts, 3);
        return <String, dynamic>{'ok': true};
      },
    );
    expect(r3.succeeded, 1);
    expect(r3.retryable, 0);
    expect(outbox.entries, isEmpty);
  });

  test('409 冲突：有 onConflict 时回调后出队；无回调直接出队；回调失败标 failed', () async {
    // 1) 有 onConflict：回调拿到条目与 409 异常，成功后出队。
    var outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 't1', {'title': 'local'});
    final conflicted = <String>[];
    final r1 = await outbox.flush(
      send: (entry) async => throw ApiException(409, 'conflict'),
      onConflict: (entry, error) async {
        conflicted.add('${entry.resource}/${entry.id}@${error.statusCode}');
      },
    );
    expect(conflicted, ['todos/t1@409']);
    expect(r1.conflicts, 1);
    expect(r1.succeeded, 0);
    expect(r1.failed, 0);
    expect(r1.delivered, 1);
    expect(outbox.entries, isEmpty);

    // 2) 无 onConflict：纯逻辑模式直接出队并计入 conflicts。
    await outbox.enqueueUpsert('todos', 't2', {'title': 'x'});
    final r2 = await outbox.flush(
      send: (entry) async => throw ApiException(409, 'conflict'),
    );
    expect(r2.conflicts, 1);
    expect(outbox.entries, isEmpty);

    // 3) onConflict 自己抛错（例如拉取服务端行失败）：保留并标 failed。
    await outbox.enqueueUpsert('todos', 't3', {'title': 'y'});
    final r3 = await outbox.flush(
      send: (entry) async => throw ApiException(409, 'conflict'),
      onConflict: (entry, error) async => throw Exception('fetch failed'),
    );
    expect(r3.failed, 1);
    expect(r3.conflicts, 0);
    expect(outbox.entries.single.id, 't3');
    expect(outbox.entries.single.isFailed, isTrue);
    expect(outbox.entries.single.lastError, contains('冲突处理失败'));
    expect(outbox.entries.single.lastError, contains('fetch failed'));
  });

  test('delete 收到 404 视为幂等成功；upsert 收到 404 标 failed', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueDelete('todos', 'gone');
    final r1 = await outbox.flush(
      send: (entry) async => throw ApiException(404, 'not found'),
    );
    expect(r1.succeeded, 1);
    expect(r1.failed, 0);
    expect(outbox.entries, isEmpty);

    await outbox.enqueueUpsert('todos', 'missing', {'title': 'z'});
    final r2 = await outbox.flush(
      send: (entry) async => throw ApiException(404, 'not found'),
    );
    expect(r2.failed, 1);
    expect(r2.succeeded, 0);
    expect(outbox.entries.single.id, 'missing');
    expect(outbox.entries.single.isFailed, isTrue);
  });

  test('同 (resource,id) 的新 upsert 替换旧 failed 记录；pending 保持入队顺序', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 't1', {'title': 'old'});
    await outbox.enqueueUpsert('todos', 't2', {'title': 'other'});
    final r1 = await outbox.flush(
      send: (entry) async {
        if (entry.id == 't1') throw ApiException(422, 'invalid');
        return <String, dynamic>{'ok': true};
      },
    );
    expect(r1.failed, 1);
    expect(r1.succeeded, 1);
    expect(outbox.entries.single.id, 't1');
    expect(outbox.entries.single.isFailed, isTrue);

    // 用户重新编辑并保存：旧 failed 记录被新负载替换为 pending。
    await outbox.enqueueUpsert('todos', 't1', {'title': 'new'});
    expect(outbox.entries, hasLength(1));
    expect(outbox.entries.single.isPending, isTrue);
    expect(outbox.entries.single.payload['title'], 'new');
    expect(outbox.failedCount, 0);

    // 对同一 pending 条目的再次操作按 FIFO 保留两条（由服务端按顺序落库）。
    await outbox.enqueueUpsert('todos', 't1', {'title': 'newer'});
    expect(outbox.pendingCount, 2);
    expect(outbox.entries[0].payload['title'], 'new');
    expect(outbox.entries[1].payload['title'], 'newer');
  });

  test('enqueue/retry/flush 会通知监听者', () async {
    final outbox = await OutboxService.load(prefs);
    var notifications = 0;
    outbox.addListener(() => notifications++);
    await outbox.enqueueUpsert('todos', 't1', {'title': 'a'});
    expect(notifications, greaterThanOrEqualTo(1));
    final before = notifications;
    await outbox.enqueueDelete('todos', 't2');
    expect(notifications, greaterThan(before));
    await outbox.flush(
      send: (entry) async {
        if (entry.id == 't1') throw ApiException(400, 'bad');
        return <String, dynamic>{'ok': true};
      },
    );
    final afterFlush = notifications;
    await outbox.retryFailed();
    expect(notifications, greaterThan(afterFlush));
  });
}
