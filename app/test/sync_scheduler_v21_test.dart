import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/sync_scheduler.dart';

void main() {
  group('SyncScheduler', () {
    test('同一资源在途时共享结果，只执行一次', () async {
      var calls = 0;
      final gates = <Completer<bool>>[];
      final scheduler = SyncScheduler(
        runTask: (resource, {required forceFull}) {
          calls++;
          final c = Completer<bool>();
          gates.add(c);
          return c.future;
        },
      );
      final a = scheduler.request('todos');
      final b = scheduler.request('todos');
      expect(calls, 1);
      // 执行中再次请求会标记需再次拉取，但仍共享同一在途结果。
      expect(scheduler.stateOf('todos'), SyncTaskState.needsRefetch);
      gates[0].complete(true);
      await Future<void>.delayed(Duration.zero);
      gates[1].complete(true);
      final ra = await a;
      final rb = await b;
      expect(ra.ok, isTrue);
      expect(rb.ok, isTrue);
      expect(ra.refetched, isTrue);
      expect(calls, 2);
      expect(scheduler.stateOf('todos'), SyncTaskState.done);
    });

    test('执行期间再次请求会补拉一轮', () async {
      var calls = 0;
      final gates = <Completer<bool>>[];
      final scheduler = SyncScheduler(
        runTask: (resource, {required forceFull}) {
          calls++;
          final c = Completer<bool>();
          gates.add(c);
          return c.future;
        },
      );
      final first = scheduler.request('transactions');
      expect(calls, 1);
      final second = scheduler.request('transactions', forceFull: true);
      expect(scheduler.stateOf('transactions'), SyncTaskState.needsRefetch);
      gates[0].complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(calls, 2);
      gates[1].complete(true);
      final out = await first;
      final out2 = await second;
      expect(out.ok, isTrue);
      expect(out.refetched, isTrue);
      expect(out2.refetched, isTrue);
      expect(scheduler.stateOf('transactions'), SyncTaskState.done);
    });

    test('失败后新请求到达也会再补拉一次', () async {
      var calls = 0;
      final gates = <Completer<bool>>[];
      final scheduler = SyncScheduler(
        runTask: (resource, {required forceFull}) {
          calls++;
          final c = Completer<bool>();
          gates.add(c);
          return c.future;
        },
      );
      final first = scheduler.request('todos');
      final second = scheduler.request('todos');
      gates[0].complete(false);
      await Future<void>.delayed(Duration.zero);
      expect(calls, 2);
      gates[1].complete(true);
      expect((await first).ok, isTrue);
      expect((await second).ok, isTrue);
    });

    test('后台并发保留一个名额给用户动作', () async {
      final active = <String>[];
      final gates = <String, Completer<bool>>{};
      final scheduler = SyncScheduler(
        maxConcurrent: 4,
        reservedForUser: 1,
        runTask: (resource, {required forceFull}) {
          active.add(resource);
          final c = Completer<bool>();
          gates[resource] = c;
          return c.future;
        },
      );
      final bg = [
        for (final r in ['a', 'b', 'c', 'd']) scheduler.request(r),
      ];
      await Future<void>.delayed(Duration.zero);
      expect(active.length, 3, reason: '后台最多 3 个并发，保留 1 个名额');
      final userFuture = scheduler.request('user', priority: 100);
      await Future<void>.delayed(Duration.zero);
      expect(active, contains('user'));
      expect(active.length, 4);
      // 逐个完成当前在途任务，直到四个后台任务与用户任务全部结束。
      while (gates.values.any((c) => !c.isCompleted)) {
        final pending = gates.values.where((c) => !c.isCompleted).toList();
        for (final c in pending) {
          c.complete(true);
        }
        await Future<void>.delayed(Duration.zero);
      }
      expect(active.length, 5);
      await Future.wait([...bg, userFuture]);
    });

    test('按优先级出队，无批次栅栏', () async {
      final started = <String>[];
      final gates = <String, Completer<bool>>{};
      final scheduler = SyncScheduler(
        maxConcurrent: 4,
        reservedForUser: 0,
        runTask: (resource, {required forceFull}) {
          started.add(resource);
          final c = Completer<bool>();
          gates[resource] = c;
          return c.future;
        },
      );
      // 先用 1 个慢任务占位，再入队三个不同优先级的任务（并发上限临时改为 1 验证顺序）。
      final scheduler2 = SyncScheduler(
        maxConcurrent: 1,
        reservedForUser: 0,
        runTask: (resource, {required forceFull}) {
          started.add(resource);
          final c = Completer<bool>();
          gates[resource] = c;
          return c.future;
        },
      );
      final low = scheduler2.request('low', priority: 0);
      final normal = scheduler2.request('normal', priority: 10);
      final high = scheduler2.request('high', priority: 100);
      expect(started, ['low']);
      gates['low']!.complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(started, ['low', 'high']);
      gates['high']!.complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(started, ['low', 'high', 'normal']);
      gates['normal']!.complete(true);
      await Future.wait([low, normal, high]);
      // 避免未使用告警
      expect(scheduler.isIdle, isTrue);
      expect(scheduler2.isIdle, isTrue);
    });

    test('代次变化后旧任务结果标记 stale 且不推进新状态', () async {
      final oldGate = Completer<bool>();
      final newGate = Completer<bool>();
      var calls = 0;
      final scheduler = SyncScheduler(
        maxConcurrent: 1,
        reservedForUser: 0,
        runTask: (resource, {required forceFull}) {
          calls++;
          return calls == 1 ? oldGate.future : newGate.future;
        },
      );
      final oldFuture = scheduler.request('todos');
      final queuedOld = scheduler.request('goals');
      // 只让 todos 进入执行：模拟并发上限已满
      scheduler.advanceEpoch();
      final queuedOutcome = await queuedOld;
      expect(queuedOutcome.stale, isTrue);
      oldGate.complete(true);
      final staleOutcome = await oldFuture;
      expect(staleOutcome.stale, isTrue);
      expect(scheduler.stateOf('todos'), SyncTaskState.failed);

      final fresh = scheduler.request('todos');
      newGate.complete(true);
      final freshOutcome = await fresh;
      expect(freshOutcome.ok, isTrue);
      expect(freshOutcome.stale, isFalse);
    });

    test('失败记录错误并回调 onFailed', () async {
      final failed = <String>[];
      final scheduler = SyncScheduler(
        runTask: (resource, {required forceFull}) async => false,
        onFailed: (r, e) => failed.add('$r:$e'),
      );
      final out = await scheduler.request('trips');
      expect(out.ok, isFalse);
      expect(scheduler.stateOf('trips'), SyncTaskState.failed);
      expect(failed.single, 'trips:failed');
    });
  });
}
