// Outbox 单飞 flush（single-flight）与同实体顺序测试。
//
// 覆盖：
//  1) 并发 flush() 共享同一个在途 Future：3 条 pending 只发送 3 次，两个调用者拿到同一结果；
//  2) flush 期间新入队的条目在同一轮链内自动补跑送一次，完成后才 resolve 共享 Future；
//  3) 补跑至多一轮：补跑期间再入队的条目留给下一次 flush；
//  4) 网络失败条目每轮只尝试一次（不在同轮链内重复尝试，包括补跑轮次）；
//  5) 同一 resource+id 的 upsert→upsert→delete 严格按入队顺序发送；
//  6) 4xx failed 条目：flush(includeFailed:false) 不自动重试，flush(includeFailed:true) 重试。

import 'dart:async';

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

  test('并发 flush 共享单飞结果：3 条 pending 只发送 3 次', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 't1', {'title': '1'});
    await outbox.enqueueUpsert('todos', 't2', {'title': '2'});
    await outbox.enqueueDelete('todos', 't3');

    var sends = 0;
    Future<Map<String, dynamic>> send(OutboxEntry entry) async {
      sends++;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      return <String, dynamic>{'ok': true};
    }

    final f1 = outbox.flush(send: send);
    final f2 = outbox.flush(send: send);
    expect(outbox.isFlushing, isTrue);
    expect(identical(f1, f2), isTrue, reason: '并发调用应共享同一个在途 Future');

    final r1 = await f1;
    final r2 = await f2;
    expect(sends, 3, reason: '每条 pending 只应发送一次，不应启动第二轮发送');
    expect(r1.succeeded, 3);
    expect(r1.conflicts, 0);
    expect(r1.failed, 0);
    expect(r1.retryable, 0);
    expect(r1.pendingRemaining, 0);
    expect(r2.succeeded, r1.succeeded);
    expect(r2.pendingRemaining, 0);
    expect(outbox.entries, isEmpty);
    expect(outbox.isFlushing, isFalse);
  });

  test('flush 期间新入队的条目在共享 Future 完成前自动补发', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 't1', {'title': 'slow'});

    final started = Completer<void>();
    final gate = Completer<void>();
    final sent = <String>[];
    final flushFuture = outbox.flush(
      send: (entry) async {
        sent.add(entry.id);
        if (entry.id == 't1') {
          if (!started.isCompleted) started.complete();
          await gate.future;
        }
        return <String, dynamic>{'ok': true};
      },
    );

    await started.future;
    expect(sent, ['t1']);
    await outbox.enqueueUpsert('todos', 't2', {'title': 'late'});
    expect(sent, ['t1'], reason: '第一轮尚未结束，新条目不应并发发送');

    gate.complete();
    final result = await flushFuture;
    expect(sent, ['t1', 't2'], reason: '新入队条目应在补跑轮次发送');
    expect(result.succeeded, 2);
    expect(result.retryable, 0);
    expect(result.pendingRemaining, 0);
    expect(result.failedRemaining, 0);
    expect(outbox.entries, isEmpty);
    expect(outbox.isFlushing, isFalse);
  });

  test('补跑至多一轮：补跑期间再入队的条目留给下一次 flush', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 't1', {'title': 'first'});

    final started = Completer<void>();
    final gate = Completer<void>();
    final secondGate = Completer<void>();
    final sent = <String>[];
    final flushFuture = outbox.flush(
      send: (entry) async {
        sent.add(entry.id);
        if (entry.id == 't1') {
          if (!started.isCompleted) started.complete();
          await gate.future;
        } else if (entry.id == 't2') {
          await secondGate.future;
        }
        return <String, dynamic>{'ok': true};
      },
    );
    await started.future;
    await outbox.enqueueUpsert('todos', 't2', {'title': 'second'});
    gate.complete();

    // 等补跑轮次开始发送 t2，再入队 t3（不应再触发第三轮）。
    while (!sent.contains('t2')) {
      await Future<void>.delayed(Duration.zero);
    }
    await outbox.enqueueUpsert('todos', 't3', {'title': 'third'});
    secondGate.complete();

    final result = await flushFuture;
    expect(sent, ['t1', 't2']);
    expect(result.succeeded, 2);
    expect(result.pendingRemaining, 1);
    expect(outbox.entries.single.id, 't3');
    expect(outbox.entries.single.isPending, isTrue);

    // 下一次 flush 正常送出剩余条目。
    final r2 = await outbox.flush(
      send: (entry) async {
        sent.add(entry.id);
        return <String, dynamic>{'ok': true};
      },
    );
    expect(sent, ['t1', 't2', 't3']);
    expect(r2.succeeded, 1);
    expect(outbox.entries, isEmpty);
  });

  test('网络失败条目每轮只尝试一次，不在同一轮链内重复尝试', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 't1', {'title': 'a'});
    await outbox.enqueueUpsert('todos', 't2', {'title': 'b'});

    var sends = 0;
    final r1 = await outbox.flush(
      send: (entry) async {
        sends++;
        throw Exception('network down');
      },
    );
    expect(sends, 2, reason: '两条各有且仅有一次尝试');
    expect(r1.retryable, 2);
    expect(r1.succeeded, 0);
    expect(r1.pendingRemaining, 2);
    expect(outbox.entries.every((e) => e.isPending), isTrue);
    expect(outbox.entries.every((e) => e.attempts == 1), isTrue);

    // 下一轮（显式再次 flush）才重新尝试：每条 attempts 再加 1。
    var sends2 = 0;
    final r2 = await outbox.flush(
      send: (entry) async {
        sends2++;
        return <String, dynamic>{'ok': true};
      },
    );
    expect(sends2, 2);
    expect(r2.succeeded, 2);
    expect(outbox.entries, isEmpty);
  });

  test('补跑轮次不会重试上一轮已网络失败的条目', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 't1', {'title': 'a'});

    final started = Completer<void>();
    final gate = Completer<void>();
    final attempted = <String>[];
    final flushFuture = outbox.flush(
      send: (entry) async {
        attempted.add(entry.id);
        if (entry.id == 't1') {
          if (!started.isCompleted) started.complete();
          await gate.future;
          throw Exception('network down');
        }
        throw Exception('network down');
      },
    );
    await started.future;
    await outbox.enqueueUpsert('todos', 't2', {'title': 'b'});
    gate.complete();

    final result = await flushFuture;
    expect(attempted, ['t1', 't2'], reason: 't1 只尝试一次；t2 在补跑轮次尝试一次');
    expect(result.retryable, 2);
    expect(result.pendingRemaining, 2);
    final t1 = outbox.entries.firstWhere((e) => e.id == 't1');
    expect(t1.attempts, 1);
    expect(t1.isPending, isTrue);
  });

  test('同一 resource+id 的 upsert→upsert→delete 严格按入队顺序发送', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 't1', {'title': 'first'});
    await outbox.enqueueUpsert('todos', 't1', {'title': 'second'});
    await outbox.enqueueDelete('todos', 't1');

    final sent = <String>[];
    final r = await outbox.flush(
      send: (entry) async {
        await Future<void>.delayed(const Duration(milliseconds: 2));
        if (entry.isDelete) {
          sent.add('delete:${entry.resource}/${entry.id}');
        } else {
          sent.add('upsert:${entry.resource}/${entry.id}:${entry.payload['title']}');
        }
        return <String, dynamic>{'ok': true};
      },
    );
    expect(sent, [
      'upsert:todos/t1:first',
      'upsert:todos/t1:second',
      'delete:todos/t1',
    ]);
    expect(r.succeeded, 3);
    expect(r.pendingRemaining, 0);
    expect(outbox.entries, isEmpty);
  });

  test('4xx failed 条目在 includeFailed:false 时不重试，includeFailed:true 时重试', () async {
    final outbox = await OutboxService.load(prefs);
    await outbox.enqueueUpsert('todos', 'bad', {'title': 'x'});

    var sends = 0;
    final r1 = await outbox.flush(
      send: (entry) async {
        sends++;
        throw ApiException(422, 'invalid payload');
      },
    );
    expect(sends, 1);
    expect(r1.failed, 1);
    expect(r1.failedRemaining, 1);
    expect(outbox.entries.single.isFailed, isTrue);
    expect(outbox.entries.single.attempts, 1);

    // 自动补发语义：不重试 failed。
    final r2 = await outbox.flush(
      includeFailed: false,
      send: (entry) async {
        sends++;
        return <String, dynamic>{'ok': true};
      },
    );
    expect(sends, 1);
    expect(r2.isEmpty, isTrue);
    expect(r2.failedRemaining, 1);
    expect(outbox.entries.single.isFailed, isTrue);

    // 手动重试语义：includeFailed:true 恢复 failed 并再次发送。
    final r3 = await outbox.flush(
      includeFailed: true,
      send: (entry) async {
        sends++;
        expect(entry.attempts, 2);
        return <String, dynamic>{'ok': true};
      },
    );
    expect(sends, 2);
    expect(r3.succeeded, 1);
    expect(r3.failed, 0);
    expect(r3.pendingRemaining, 0);
    expect(r3.failedRemaining, 0);
    expect(outbox.entries, isEmpty);
  });
}
