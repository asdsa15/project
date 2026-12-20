import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/todo_group.dart';

Map<String, dynamic> _todo(
  String id, {
  Object? due,
  int? top,
  int? done,
  String? createdAt,
}) =>
    {
      'id': id,
      'due_date': ?due,
      'is_top_focus': ?top,
      'is_completed': ?done,
      'created_at': ?createdAt,
    };

List<String> _ids(List<Map<String, dynamic>> list) =>
    [for (final t in list) t['id'].toString()];

void main() {
  final now = DateTime(2026, 12, 20, 10, 0); // 周日 10:00

  group('parseTodoDue', () {
    test('区分仅日期与带时刻', () {
      final dateOnly = parseTodoDue('2026-12-20')!;
      expect(dateOnly.hasTime, isFalse);
      expect(dateOnly.at, DateTime(2026, 12, 20));

      final withTime = parseTodoDue('2026-12-20 18:30')!;
      expect(withTime.hasTime, isTrue);
      expect(withTime.at, DateTime(2026, 12, 20, 18, 30));

      final iso = parseTodoDue('2026-12-20T09:05:30')!;
      expect(iso.hasTime, isTrue);
      expect(iso.at, DateTime(2026, 12, 20, 9, 5, 30));
    });

    test('空值/null/非法日期返回 null', () {
      expect(parseTodoDue(null), isNull);
      expect(parseTodoDue(''), isNull);
      expect(parseTodoDue('null'), isNull);
      expect(parseTodoDue('2026-02-30'), isNull);
      expect(parseTodoDue('not-a-date'), isNull);
    });
  });

  group('仅日期：当天不逾期，次日才逾期', () {
    test('当天 00:00 与 23:59 都是今天，不逾期', () {
      final t = _todo('a', due: '2026-12-20');
      expect(todoTiming(t, DateTime(2026, 12, 20, 0, 0)), TodoTiming.today);
      expect(todoTiming(t, DateTime(2026, 12, 20, 23, 59)), TodoTiming.today);
      expect(todoTiming(t, DateTime(2026, 12, 21, 0, 0)), TodoTiming.overdue);
      expect(todoTiming(t, DateTime(2026, 12, 19, 23, 59)), TodoTiming.later);
    });

    test('当天显示「今天截止」', () {
      expect(formatTodoDue('2026-12-20', DateTime(2026, 12, 20, 0, 0)), '今天截止');
      expect(formatTodoDue('2026-12-20', DateTime(2026, 12, 20, 23, 59)), '今天截止');
    });

    test('明天与更晚不逾期，显示日期', () {
      final nowLate = DateTime(2026, 12, 20, 23, 59);
      final tomorrow = _todo('t', due: '2026-12-21');
      expect(todoTiming(tomorrow, nowLate), TodoTiming.later);
      expect(formatTodoDue('2026-12-21', nowLate), '明天截止');
      expect(formatTodoDue('2026-12-25', now), '12月25日截止');
      expect(formatTodoDue('2027-01-03', now), '2027年1月3日截止');
    });

    test('昨天及更早逾期', () {
      expect(todoTiming(_todo('y', due: '2026-12-19'), now), TodoTiming.overdue);
      expect(formatTodoDue('2026-12-19', now), '已逾期 · 昨天截止');
      expect(formatTodoDue('2026-12-18', now), '已逾期 · 12月18日截止');
      expect(
        formatTodoDue('2026-12-18', now, markOverdue: false),
        '12月18日截止',
      );
    });
  });

  group('带时刻：过点才逾期', () {
    test('今天到点前/正好到点算今天，过点后逾期', () {
      final t = _todo('a', due: '2026-12-20 18:30');
      expect(todoTiming(t, DateTime(2026, 12, 20, 10, 0)), TodoTiming.today);
      expect(todoTiming(t, DateTime(2026, 12, 20, 18, 30)), TodoTiming.today);
      expect(todoTiming(t, DateTime(2026, 12, 20, 18, 31)), TodoTiming.overdue);
      expect(todoTiming(t, DateTime(2026, 12, 21, 0, 0)), TodoTiming.overdue);

      expect(formatTodoDue('2026-12-20 18:30', now), '今天 18:30 截止');
      expect(
        formatTodoDue('2026-12-20 18:30', DateTime(2026, 12, 20, 18, 31)),
        '已逾期 · 今天 18:30 截止',
      );
    });

    test('今天 00:00 的带时刻项在当天 00:00 不算逾期，00:01 起逾期', () {
      final t = _todo('mid', due: '2026-12-20 00:00');
      expect(todoTiming(t, DateTime(2026, 12, 20, 0, 0)), TodoTiming.today);
      expect(todoTiming(t, DateTime(2026, 12, 20, 0, 1)), TodoTiming.overdue);
      // 仅日期 00:00 同一时刻不逾期，二者确实区分。
      final d = _todo('date', due: '2026-12-20');
      expect(todoTiming(d, DateTime(2026, 12, 20, 0, 1)), TodoTiming.today);
    });

    test('明天带时刻仍是以后，不显示今日逾期', () {
      final t = _todo('tmr', due: '2026-12-21 08:00');
      expect(todoTiming(t, DateTime(2026, 12, 20, 23, 59)), TodoTiming.later);
      expect(formatTodoDue('2026-12-21 08:00', now), '明天 08:00 截止');
      expect(formatTodoDue('2026-12-22 08:00', now), '12月22日 08:00 截止');
      expect(
        formatTodoDue('2026-12-19 23:00', now),
        '已逾期 · 昨天 23:00 截止',
      );
    });
  });

  group('groupTodos', () {
    test('分为已置顶/逾期/今天/以后，完成项单独列出且不计逾期', () {
      final todos = [
        _todo('p-past', due: '2026-12-18', top: 1),
        _todo('p-future', due: '2026-12-30', top: 1),
        _todo('overdue-date', due: '2026-12-19'),
        _todo('overdue-time', due: '2026-12-20 09:00'),
        _todo('today-date', due: '2026-12-20'),
        _todo('today-time', due: '2026-12-20 18:30'),
        _todo('later-date', due: '2026-12-21'),
        _todo('later-time', due: '2026-12-22 08:00'),
        _todo('no-due'),
        _todo('done-past', due: '2026-12-18', done: 1),
        _todo('done-pinned', due: '2026-12-18', done: 1, top: 1),
      ];
      final g = groupTodos(todos, now);

      expect(_ids(g.pinned), ['p-past', 'p-future']);
      expect(_ids(g.overdue), ['overdue-date', 'overdue-time']);
      expect(_ids(g.today), ['today-date', 'today-time']);
      expect(_ids(g.later), ['later-date', 'later-time', 'no-due']);
      expect(_ids(g.completed), ['done-past', 'done-pinned']);
      expect(g.activeCount, 9);

      // 置顶项虽然在 pinned 组，仍保留真实的时间状态供 UI 打「已逾期」标记。
      expect(todoTiming(todos[0], now), TodoTiming.overdue);
      expect(todoTiming(todos[1], now), TodoTiming.later);
      // 完成项不计逾期。
      expect(todoTiming(todos[9], now), TodoTiming.completed);
      expect(todoTiming(todos[10], now), TodoTiming.completed);
    });

    test('明天的普通任务不会进入逾期/今天', () {
      final g = groupTodos([_todo('tmr', due: '2026-12-21')], now);
      expect(g.overdue, isEmpty);
      expect(g.today, isEmpty);
      expect(_ids(g.later), ['tmr']);
    });

    test('分组互斥且不丢项', () {
      final todos = [
        for (var i = 0; i < 40; i++)
          _todo(
            't$i',
            due: i.isEven ? '2026-12-${(i % 28 + 1).toString().padLeft(2, '0')}' : null,
            top: i % 7 == 0 ? 1 : 0,
            done: i % 5 == 0 ? 1 : 0,
          ),
      ];
      final before = todos.map((t) => Map<String, dynamic>.from(t)).toList();
      final g = groupTodos(todos, now);
      final allIds = [
        ..._ids(g.pinned),
        ..._ids(g.overdue),
        ..._ids(g.today),
        ..._ids(g.later),
        ..._ids(g.completed),
      ];
      expect(allIds.length, todos.length);
      expect(allIds.toSet().length, todos.length);
      // 纯函数：不修改入参。
      expect(todos.length, before.length);
      for (var i = 0; i < todos.length; i++) {
        expect(todos[i], before[i]);
      }
      // 完成项不会出现在逾期组。
      expect(_ids(g.overdue).any((id) => g.completed.any((t) => t['id'] == id)), isFalse);
    });

    test('组内按截止时间升序，无截止排最后，同截止时间新建在前', () {
      final todos = [
        _todo('late-no-due', createdAt: '2026-12-01'),
        _todo('early-no-due', createdAt: '2026-12-10'),
        _todo('later', due: '2026-12-25', createdAt: '2026-12-01'),
        _todo('later-old', due: '2026-12-22', createdAt: '2026-12-01'),
        _todo('later-new', due: '2026-12-22', createdAt: '2026-12-10'),
      ];
      final g = groupTodos(todos, now);
      expect(_ids(g.later), [
        'later-new',
        'later-old',
        'later',
        'early-no-due',
        'late-no-due',
      ]);
    });

    test('空列表', () {
      final g = groupTodos(const [], now);
      expect(g.isEmpty, isTrue);
      expect(g.activeCount, 0);
    });
  });

  group('formatTodoDue 其他', () {
    test('无截止或无法解析返回 null', () {
      expect(formatTodoDue(null, now), isNull);
      expect(formatTodoDue('', now), isNull);
      expect(formatTodoDue('oops', now), isNull);
    });

    test('带时区的 ISO 时间可解析为有时刻项', () {
      final due = parseTodoDue('2026-12-20T09:30:00.000Z');
      expect(due, isNotNull);
      expect(due!.hasTime, isTrue);
    });
  });
}
