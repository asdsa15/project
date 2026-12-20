import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/focus_timer.dart';

void main() {
  final t0 = DateTime(2026, 12, 20, 9, 0, 0);

  group('FocusTimer 初始状态', () {
    test('默认 25 分钟：未开始、未完成、剩余 1500 秒', () {
      final timer = FocusTimer();
      expect(timer.plannedSeconds, 1500);
      expect(timer.running, isFalse);
      expect(timer.startedAt, isNull);
      expect(timer.accumulatedMs, 0);
      expect(timer.hasStarted, isFalse);
      expect(timer.elapsedMs(t0), 0);
      expect(timer.elapsedSeconds(t0), 0);
      expect(timer.remainingSeconds(t0), 1500);
      expect(timer.isFinished(t0), isFalse);
    });

    test('可自定义 plannedSeconds；非法值（<=0）夹到 1', () {
      expect(FocusTimer(plannedSeconds: 2700).plannedSeconds, 2700);
      expect(FocusTimer(plannedSeconds: 0).plannedSeconds, 1);
      expect(FocusTimer(plannedSeconds: -5).plannedSeconds, 1);
      final t = FocusTimer(plannedSeconds: 2700);
      expect(t.remainingSeconds(t0), 2700);
      expect(t.isFinished(t0), isFalse);
    });
  });

  group('start / elapsed / remaining', () {
    test('start 记录 startedAt 并进入 running；10 秒后 elapsed=10、remaining=1490', () {
      final timer = FocusTimer()..start(t0);
      expect(timer.running, isTrue);
      expect(timer.startedAt, t0);
      expect(timer.hasStarted, isTrue);
      final at = t0.add(const Duration(seconds: 10));
      expect(timer.elapsedMs(at), 10000);
      expect(timer.elapsedSeconds(at), 10);
      expect(timer.remainingSeconds(at), 1490);
      expect(timer.isFinished(at), isFalse);
    });

    test('后台挂起跳时：start 后直接跳到 600 秒，elapsed 仍按真实流逝时间算', () {
      final timer = FocusTimer()..start(t0);
      // 模拟后台没有 tick：只在 10 分钟后回到前台传一次 now。
      final at = t0.add(const Duration(minutes: 10));
      expect(timer.elapsedSeconds(at), 600);
      expect(timer.remainingSeconds(at), 900);
      expect(timer.isFinished(at), isFalse);
    });

    test('elapsed 向下取整到整秒；remaining = planned - elapsed', () {
      final timer = FocusTimer(plannedSeconds: 60)..start(t0);
      final at = t0.add(const Duration(milliseconds: 1999));
      expect(timer.elapsedMs(at), 1999);
      expect(timer.elapsedSeconds(at), 1);
      expect(timer.remainingSeconds(at), 59);
    });

    test('未开始时 now 如何变化 elapsed 都是 0，remaining 恒为 planned', () {
      final timer = FocusTimer();
      expect(timer.elapsedSeconds(t0.add(const Duration(hours: 3))), 0);
      expect(timer.remainingSeconds(t0.add(const Duration(hours: 3))), 1500);
      expect(timer.isFinished(t0.add(const Duration(hours: 3))), isFalse);
    });
  });

  group('pause / resume', () {
    test('暂停结算 accum 并清 startedAt/running，之后时间流逝不再增加', () {
      final timer = FocusTimer()..start(t0);
      final pauseAt = t0.add(const Duration(minutes: 5));
      timer.pause(pauseAt);
      expect(timer.running, isFalse);
      expect(timer.startedAt, isNull);
      expect(timer.accumulatedMs, 300000);
      expect(timer.elapsedSeconds(pauseAt), 300);
      // 暂停后即使过了一小时，elapsed 仍停在 5 分钟。
      final later = pauseAt.add(const Duration(hours: 1));
      expect(timer.elapsedMs(later), 300000);
      expect(timer.elapsedSeconds(later), 300);
      expect(timer.remainingSeconds(later), 1200);
    });

    test('继续以 resume 的 now 为新起点，暂停期间不计时', () {
      final timer = FocusTimer()..start(t0);
      timer.pause(t0.add(const Duration(minutes: 5))); // accum 300s
      final resumeAt = t0.add(const Duration(minutes: 20)); // 暂停了 15 分钟
      timer.resume(resumeAt);
      expect(timer.running, isTrue);
      expect(timer.startedAt, resumeAt);
      // 继续后 10 秒：300 + 10 = 310 秒（暂停的 15 分钟不计入）。
      final at = resumeAt.add(const Duration(seconds: 10));
      expect(timer.elapsedSeconds(at), 310);
      expect(timer.remainingSeconds(at), 1190);
    });

    test('多次暂停/继续累计正确', () {
      final timer = FocusTimer(plannedSeconds: 3600)..start(t0);
      timer.pause(t0.add(const Duration(seconds: 100))); // 100
      final r1 = t0.add(const Duration(seconds: 500));
      timer.resume(r1);
      timer.pause(r1.add(const Duration(seconds: 200))); // 300
      final r2 = t0.add(const Duration(seconds: 1000));
      timer.resume(r2);
      final at = r2.add(const Duration(seconds: 50)); // 350
      expect(timer.elapsedSeconds(at), 350);
      expect(timer.remainingSeconds(at), 3250);
    });

    test('未运行时 pause 无副作用；运行中重复 pause 不重复结算', () {
      final timer = FocusTimer();
      timer.pause(t0);
      expect(timer.accumulatedMs, 0);
      expect(timer.running, isFalse);

      timer.start(t0);
      timer.pause(t0.add(const Duration(seconds: 30)));
      timer.pause(t0.add(const Duration(seconds: 90)));
      expect(timer.accumulatedMs, 30000);
      expect(timer.elapsedSeconds(t0.add(const Duration(seconds: 200))), 30);
    });

    test('运行中重复 resume 不会重置起点', () {
      final timer = FocusTimer()..start(t0);
      timer.resume(t0.add(const Duration(seconds: 40)));
      expect(timer.startedAt, t0);
      expect(timer.elapsedSeconds(t0.add(const Duration(seconds: 50))), 50);
    });

    test('从未 start 直接 resume 等价于从该时刻开始', () {
      final timer = FocusTimer();
      final r = t0.add(const Duration(seconds: 5));
      timer.resume(r);
      expect(timer.running, isTrue);
      expect(timer.startedAt, r);
      expect(timer.elapsedSeconds(r.add(const Duration(seconds: 7))), 7);
    });
  });

  group('时钟回拨（单调不回退）', () {
    test('运行中时钟回拨：elapsed 不减小，恢复前进后从高水位继续', () {
      final timer = FocusTimer()..start(t0);
      expect(timer.elapsedSeconds(t0.add(const Duration(seconds: 100))), 100);
      // 时钟回拨 60 秒。
      final back = t0.add(const Duration(seconds: 40));
      expect(timer.elapsedSeconds(back), 100);
      expect(timer.remainingSeconds(back), 1400);
      // 回拨后的时间继续走 30 秒仍没追上高水位（t0+70s < t0+100s）：保持 100 秒。
      expect(timer.elapsedSeconds(back.add(const Duration(seconds: 30))), 100);
      // 追上高水位后继续前进：从高水位继续累计（t0+130s → 130 秒，不会因回拨多算 60 秒）。
      final later = back.add(const Duration(seconds: 90));
      expect(timer.elapsedSeconds(later), 130);
      expect(timer.remainingSeconds(later), 1370);
    });

    test('now 早于 startedAt：本段按 0 计，不会出现负数', () {
      final timer = FocusTimer()..start(t0);
      final before = t0.subtract(const Duration(seconds: 30));
      expect(timer.elapsedMs(before), 0);
      expect(timer.elapsedSeconds(before), 0);
      expect(timer.remainingSeconds(before), 1500);
      timer.pause(before);
      expect(timer.accumulatedMs, 0);
      expect(timer.running, isFalse);
    });

    test('结算后时钟回拨：pause 与 resume 都以高水位为准', () {
      final timer = FocusTimer()..start(t0);
      final at = t0.add(const Duration(seconds: 60));
      timer.pause(at); // accum 60s
      expect(timer.accumulatedMs, 60000);
      // 时钟回拨到开始后 20 秒再继续。
      final resumeAt = t0.add(const Duration(seconds: 20));
      timer.resume(resumeAt);
      expect(timer.elapsedSeconds(resumeAt), 60);
      expect(
        timer.elapsedSeconds(resumeAt.add(const Duration(seconds: 10))),
        70,
      );
    });
  });

  group('归零 / isFinished 边界', () {
    test('1499 秒未完成，1500 秒恰好完成', () {
      final timer = FocusTimer()..start(t0);
      expect(timer.elapsedSeconds(t0.add(const Duration(seconds: 1499))), 1499);
      expect(timer.remainingSeconds(t0.add(const Duration(seconds: 1499))), 1);
      expect(timer.isFinished(t0.add(const Duration(seconds: 1499))), isFalse);

      final atEnd = t0.add(const Duration(seconds: 1500));
      expect(timer.elapsedSeconds(atEnd), 1500);
      expect(timer.remainingSeconds(atEnd), 0);
      expect(timer.isFinished(atEnd), isTrue);
    });

    test('超时后 elapsed 继续增长但 remaining 夹在 0（不为负）', () {
      final timer = FocusTimer(plannedSeconds: 60)..start(t0);
      final late = t0.add(const Duration(seconds: 90));
      expect(timer.elapsedSeconds(late), 90);
      expect(timer.remainingSeconds(late), 0);
      expect(timer.isFinished(late), isTrue);
      final veryLate = t0.add(const Duration(hours: 2));
      expect(timer.remainingSeconds(veryLate), 0);
      expect(timer.elapsedSeconds(veryLate), 7200);
    });

    test('到点后暂停：结算 elapsed 并保持已完成', () {
      final timer = FocusTimer(plannedSeconds: 30)..start(t0);
      final late = t0.add(const Duration(seconds: 45));
      timer.pause(late);
      expect(timer.accumulatedMs, 45000);
      expect(timer.isFinished(late.add(const Duration(hours: 1))), isTrue);
      expect(timer.remainingSeconds(late.add(const Duration(hours: 1))), 0);
    });

    test('计划 1 秒：0 秒未完成，1 秒完成', () {
      final timer = FocusTimer(plannedSeconds: 1)..start(t0);
      expect(timer.isFinished(t0), isFalse);
      expect(timer.remainingSeconds(t0), 1);
      expect(timer.isFinished(t0.add(const Duration(seconds: 1))), isTrue);
    });
  });

  group('extend / setPlannedSeconds / reset', () {
    test('extend 增加计划时长与剩余时间；非正数被忽略', () {
      final timer = FocusTimer()..start(t0);
      final at = t0.add(const Duration(seconds: 100));
      timer.extend(300);
      expect(timer.plannedSeconds, 1800);
      expect(timer.remainingSeconds(at), 1700);
      timer.extend(0);
      timer.extend(-60);
      expect(timer.plannedSeconds, 1800);
    });

    test('已到点后 extend 可以重新变为未完成', () {
      final timer = FocusTimer(plannedSeconds: 60)..start(t0);
      final at = t0.add(const Duration(seconds: 60));
      expect(timer.isFinished(at), isTrue);
      timer.extend(120);
      expect(timer.plannedSeconds, 180);
      expect(timer.isFinished(at), isFalse);
      expect(timer.remainingSeconds(at), 120);
      expect(timer.isFinished(at.add(const Duration(seconds: 120))), isTrue);
    });

    test('reset 回到未开始但保留 plannedSeconds；之后 elapsed 从 0 重算', () {
      final timer = FocusTimer()..start(t0);
      timer.extend(300); // 1800
      timer.pause(t0.add(const Duration(seconds: 200)));
      expect(timer.elapsedSeconds(t0.add(const Duration(seconds: 500))), 200);
      timer.reset();
      expect(timer.plannedSeconds, 1800);
      expect(timer.running, isFalse);
      expect(timer.startedAt, isNull);
      expect(timer.accumulatedMs, 0);
      expect(timer.hasStarted, isFalse);
      expect(timer.elapsedSeconds(t0.add(const Duration(seconds: 500))), 0);
      expect(
        timer.remainingSeconds(t0.add(const Duration(seconds: 500))),
        1800,
      );
      expect(timer.isFinished(t0.add(const Duration(hours: 2))), isFalse);
    });

    test('start 重新开始会清空上一轮累计与高水位', () {
      final timer = FocusTimer()..start(t0);
      timer.pause(t0.add(const Duration(seconds: 240)));
      final second = t0.add(const Duration(minutes: 10));
      timer.start(second);
      expect(timer.accumulatedMs, 0);
      expect(timer.startedAt, second);
      expect(timer.elapsedSeconds(second), 0);
      expect(timer.elapsedSeconds(second.add(const Duration(seconds: 5))), 5);
    });

    test('setPlannedSeconds 切换预设：非法值忽略，空闲时立即反映到 remaining', () {
      final timer = FocusTimer();
      timer.setPlannedSeconds(2700);
      expect(timer.plannedSeconds, 2700);
      expect(timer.remainingSeconds(t0), 2700);
      timer.setPlannedSeconds(0);
      timer.setPlannedSeconds(-10);
      expect(timer.plannedSeconds, 2700);
    });
  });

  group('序列化（可选能力）', () {
    test('toJson/fromJson 往返保留计划、累计与运行起点', () {
      final timer = FocusTimer(plannedSeconds: 900)..start(t0);
      timer.pause(t0.add(const Duration(seconds: 40)));
      timer.resume(t0.add(const Duration(seconds: 100)));
      final restored = FocusTimer.fromJson(timer.toJson());
      expect(restored.plannedSeconds, 900);
      expect(restored.accumulatedMs, 40000);
      expect(restored.running, isTrue);
      expect(restored.startedAt, t0.add(const Duration(seconds: 100)));
      final at = t0.add(const Duration(seconds: 130));
      expect(restored.elapsedSeconds(at), 70);
      expect(restored.remainingSeconds(at), 830);
    });

    test('fromJson 容忍缺字段与坏时间', () {
      final empty = FocusTimer.fromJson(const <String, dynamic>{});
      expect(empty.plannedSeconds, 1500);
      expect(empty.running, isFalse);
      expect(empty.accumulatedMs, 0);
      final bad = FocusTimer.fromJson(const <String, dynamic>{
        'planned_seconds': 600,
        'running': true,
        'started_at': 'not-a-date',
        'accumulated_ms': 5000,
      });
      expect(bad.plannedSeconds, 600);
      expect(bad.running, isFalse);
      expect(bad.accumulatedMs, 5000);
      expect(bad.startedAt, isNull);
    });
  });
}
