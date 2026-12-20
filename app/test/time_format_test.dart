// 留言时间解析/展示：服务端 UTC → 本地时区，今天/昨天/今年/跨年格式。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/time_format.dart';

void main() {
  group('parseServerTime', () {
    test('带 Z 的 UTC 时间解析为本地时间，时刻不变', () {
      final parsed = parseServerTime('2026-12-20T04:34:00Z');
      expect(parsed, isNotNull);
      expect(parsed!.isUtc, isFalse, reason: '返回的应是本地时间');
      expect(parsed.millisecondsSinceEpoch,
          DateTime.utc(2026, 12, 20, 4, 34).millisecondsSinceEpoch);
    });

    test('带 +08:00 偏移的时间与对应 UTC 是同一时刻', () {
      final parsed = parseServerTime('2026-12-20T12:34:00+08:00');
      expect(parsed, isNotNull);
      expect(parsed!.millisecondsSinceEpoch,
          DateTime.utc(2026, 12, 20, 4, 34).millisecondsSinceEpoch);
    });

    test('没有时区后缀的历史数据按 UTC 处理', () {
      final parsed = parseServerTime('2026-12-20T04:34:00');
      expect(parsed, isNotNull);
      expect(parsed!.millisecondsSinceEpoch,
          DateTime.utc(2026, 12, 20, 4, 34).millisecondsSinceEpoch);
      // 空格分隔的 'yyyy-MM-dd HH:mm:ss' 同样按 UTC。
      final spaced = parseServerTime('2026-12-20 04:34:00');
      expect(spaced!.millisecondsSinceEpoch, parsed.millisecondsSinceEpoch);
    });

    test('毫秒与空格/偏移混用也能解析', () {
      final parsed = parseServerTime('2026-12-20 04:34:00.250Z');
      expect(parsed, isNotNull);
      expect(parsed!.millisecondsSinceEpoch,
          DateTime.utc(2026, 12, 20, 4, 34, 0, 250).millisecondsSinceEpoch);
    });

    test('空值 / 非法文本返回 null；纯日期按本地日历日解析', () {
      expect(parseServerTime(null), isNull);
      expect(parseServerTime(''), isNull);
      expect(parseServerTime('   '), isNull);
      expect(parseServerTime('not-a-time'), isNull);
      final dateOnly = parseServerTime('2026-12-20');
      expect(dateOnly, isNotNull);
      expect(dateOnly!.year, 2026);
      expect(dateOnly.month, 12);
      expect(dateOnly.day, 20);
    });
  });

  group('formatMessageTime', () {
    final now = DateTime(2026, 12, 20, 12, 35);

    test('今天 → HH:mm（按本地日历日，而不是 UTC 日历日）', () {
      final local = DateTime(2026, 12, 20, 0, 30);
      final raw = local.toUtc().toIso8601String();
      expect(formatMessageTime(raw, now: now), '00:30');
    });

    test('昨天 → 昨天 HH:mm', () {
      final local = DateTime(2026, 12, 19, 23, 50);
      expect(formatMessageTime(local.toUtc().toIso8601String(), now: now),
          '昨天 23:50');
    });

    test('今年更早 → MM-dd HH:mm', () {
      final local = DateTime(2026, 12, 18, 4, 34);
      expect(formatMessageTime(local.toUtc().toIso8601String(), now: now),
          '12-18 04:34');
    });

    test('跨年 → yyyy-MM-dd HH:mm', () {
      final nextYear = DateTime(2027, 1, 2, 10, 0);
      final local = DateTime(2026, 12, 31, 23, 59);
      expect(
          formatMessageTime(local.toUtc().toIso8601String(), now: nextYear),
          '2026-12-31 23:59');
    });

    test('now 传 UTC 也按本地日历日比较', () {
      final local = DateTime(2026, 12, 20, 8, 5);
      expect(
          formatMessageTime(local.toUtc().toIso8601String(),
              now: now.toUtc()),
          '08:05');
    });

    test('非法/空值不崩：空 → 空串，非法文本原样返回', () {
      expect(formatMessageTime(null, now: now), '');
      expect(formatMessageTime('', now: now), '');
      expect(formatMessageTime('bad-time', now: now), 'bad-time');
    });

    test('北京时间（UTC+8）：UTC 04:34 显示为 12:34，而不是 04:34', () {
      final offset = DateTime(2026, 12, 20, 12, 35).timeZoneOffset;
      if (offset == const Duration(hours: 8)) {
        expect(formatMessageTime('2026-12-20T04:34:00Z', now: now), '12:34');
        expect(formatMessageTime('2026-12-20T04:34:00', now: now), '12:34');
        // 截图场景：北京时间 12-21 12:35 看 12-20 04:34Z 的留言 → 昨天 12:34。
        expect(
            formatMessageTime('2026-12-20T04:34:00Z',
                now: DateTime(2026, 12, 21, 12, 35)),
            '昨天 12:34');
        // UTC 还是 2026-12-31，本地已是 2027-01-01：按本地日历日算「今天」。
        expect(
            formatMessageTime('2026-12-31T16:30:00Z',
                now: DateTime(2027, 1, 1, 0, 40)),
            '00:30');
        // 本地跨年且不是今天/昨天 → 带年份完整格式（本地 2026-12-31 00:30）。
        expect(
            formatMessageTime('2026-12-30T16:30:00Z',
                now: DateTime(2027, 1, 2, 10, 0)),
            '2026-12-31 00:30');
      } else {
        // 非 UTC+8 机器（如 CI）只验证与本地时区换算一致，不把 +8 写死。
        final local = DateTime.utc(2026, 12, 20, 4, 34).toLocal();
        final expected =
            '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
        expect(formatMessageTime('2026-12-20T04:34:00Z', now: local), expected);
      }
    });
  });
}
