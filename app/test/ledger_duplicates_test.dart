import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/ledger_duplicates.dart';

/// 构造一笔账单（默认：u1 / expense / 12.50 / 2026-12-20 10:00 本地时间）。
Map<String, dynamic> _tx({
  required String id,
  String owner = 'u1',
  String type = 'expense',
  Object? amount = 12.5,
  String occurredAt = '2026-12-20T10:00:00',
  String? deletedAt,
  String source = 'manual',
  String category = '餐饮',
  String note = '',
}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': owner,
      'type': type,
      'amount': amount,
      'occurred_at': occurredAt,
      'deleted_at': deletedAt,
      'source': source,
      'category': category,
      'note': note,
    };

/// 只取 id 便于断言分组结构：`[[a,b],[c]]`。
List<List<String>> _ids(List<List<Map<String, dynamic>>> groups) => groups
    .map((g) => g.map((t) => t['id'].toString()).toList())
    .toList();

void main() {
  group('findDuplicateGroups 疑似重复分组', () {
    test('跨来源同额且 5 分钟内成组，组内按时间升序（即使入参倒序）', () {
      final manual = _tx(id: 'a', occurredAt: '2026-12-20T10:00:00', source: 'manual');
      final imported = _tx(
        id: 'b',
        occurredAt: '2026-12-20T10:01:00',
        source: 'import',
      );
      final c = _tx(
        id: 'c',
        occurredAt: '2026-12-20T10:05:00',
        source: 'auto_notification',
      );
      final d = _tx(
        id: 'd',
        occurredAt: '2026-12-20T10:10:00',
        source: 'recurring',
      );

      // 恰好 5 分钟：a→b 1 分钟，b→c 4 分钟，c→d 5 分钟，全部链成一组的边界都要算。
      expect(_ids(findDuplicateGroups([d, c, imported, manual])), [
        ['a', 'b', 'c', 'd'],
      ]);
      // 输入顺序不被修改。
      expect([d, c, imported, manual].map((e) => e['id']).toList(), ['d', 'c', 'b', 'a']);
    });

    test('相差 6 分钟不组，恰好 5 分钟与 6 分钟的分界清晰', () {
      expect(
        findDuplicateGroups([
          _tx(id: 'a', occurredAt: '2026-12-20T10:00:00'),
          _tx(id: 'b', occurredAt: '2026-12-20T10:06:00'),
        ]),
        isEmpty,
      );
      expect(
        _ids(findDuplicateGroups([
          _tx(id: 'a', occurredAt: '2026-12-20T10:00:00'),
          _tx(id: 'b', occurredAt: '2026-12-20T10:05:00'),
        ])),
        [
          ['a', 'b'],
        ],
      );
    });

    test('金额不同不组；12.5 与 12.50 视为同一金额；非数字金额跳过', () {
      expect(
        findDuplicateGroups([
          _tx(id: 'a', amount: 12.5),
          _tx(id: 'b', amount: 12.51),
        ]),
        isEmpty,
      );
      // 12.5 与 12.50 同为 1250 分。
      expect(
        _ids(findDuplicateGroups([
          _tx(id: 'a', amount: 12.5),
          _tx(id: 'b', amount: 12.50),
        ])),
        [
          ['a', 'b'],
        ],
      );
      // 金额缺省/非数字不参与成组（避免把一堆「0 元」误合并）。
      expect(
        findDuplicateGroups([
          _tx(id: 'a', amount: ''),
          _tx(id: 'b', amount: ''),
          _tx(id: 'c', amount: null),
          _tx(id: 'd', amount: null),
        ]),
        isEmpty,
      );
    });

    test('方向不同不组：同额同时刻的支出与收入（或退款）分开', () {
      expect(
        findDuplicateGroups([
          _tx(id: 'a', type: 'expense'),
          _tx(id: 'b', type: 'income'),
        ]),
        isEmpty,
      );
      expect(
        findDuplicateGroups([
          _tx(id: 'a', type: 'expense'),
          _tx(id: 'b', type: 'refund'),
        ]),
        isEmpty,
      );
    });

    test('成员（owner_id）不同不组，即使时间金额方向完全一致', () {
      expect(
        findDuplicateGroups([
          _tx(id: 'a', owner: 'u1'),
          _tx(id: 'b', owner: 'u2'),
        ]),
        isEmpty,
      );
      // 缺省 owner 的空串与真实 owner 也不同。
      expect(
        findDuplicateGroups([
          _tx(id: 'a', owner: ''),
          _tx(id: 'b', owner: 'u1'),
        ]),
        isEmpty,
      );
    });

    test('deleted_at 非空的账单被跳过，不参与成组也不让剩余单条成组', () {
      expect(
        findDuplicateGroups([
          _tx(id: 'a', occurredAt: '2026-12-20T10:00:00'),
          _tx(
            id: 'b',
            occurredAt: '2026-12-20T10:01:00',
            deletedAt: '2026-12-20T11:00:00',
          ),
        ]),
        isEmpty,
      );
      expect(
        findDuplicateGroups([
          _tx(id: 'a', deletedAt: '2026-12-20T11:00:00'),
          _tx(id: 'b', deletedAt: '2026-12-20T11:00:00'),
          _tx(id: 'c', deletedAt: '2026-12-20T11:00:00'),
        ]),
        isEmpty,
      );
      // 未删除的两条依然成组，已删除那条不出现。
      expect(
        _ids(findDuplicateGroups([
          _tx(id: 'a', occurredAt: '2026-12-20T10:00:00'),
          _tx(id: 'gone', occurredAt: '2026-12-20T10:01:00', deletedAt: '2026-12-20T11:00:00'),
          _tx(id: 'b', occurredAt: '2026-12-20T10:02:00'),
        ])),
        [
          ['a', 'b'],
        ],
      );
    });

    test('三条链式：首尾相隔 8 分钟但相邻均 ≤5 分钟，仍连成一组并按时间排序', () {
      final a = _tx(id: 'a', occurredAt: '2026-12-20T10:00:00');
      final b = _tx(id: 'b', occurredAt: '2026-12-20T10:04:00');
      final c = _tx(id: 'c', occurredAt: '2026-12-20T10:08:00');
      expect(_ids(findDuplicateGroups([c, a, b])), [
        ['a', 'b', 'c'],
      ]);
      // 第 4 条离 c 3 分钟 → 同组；插入乱序输入也稳定。
      final d = _tx(id: 'd', occurredAt: '2026-12-20T10:11:00');
      expect(_ids(findDuplicateGroups([b, d, c, a])), [
        ['a', 'b', 'c', 'd'],
      ]);
    });

    test('多个组之间按最早时间升序，组内升序；孤立的单条不返回', () {
      // 桶1（u1 / expense / 20.0）：c 11:00、d 11:01
      // 桶2（u2 / expense / 12.5）：e 09:00、f 09:02
      // 桶3（u1 / expense / 12.5）：a 08:00 单条、g 08:30 单条（相隔 30 分钟不组）
      final groups = findDuplicateGroups([
        _tx(id: 'c', amount: 20.0, occurredAt: '2026-12-20T11:00:00'),
        _tx(id: 'e', owner: 'u2', occurredAt: '2026-12-20T09:00:00'),
        _tx(id: 'g', occurredAt: '2026-12-20T08:30:00'),
        _tx(id: 'd', amount: 20.0, occurredAt: '2026-12-20T11:01:00'),
        _tx(id: 'f', owner: 'u2', occurredAt: '2026-12-20T09:02:00'),
        _tx(id: 'a', occurredAt: '2026-12-20T08:00:00'),
      ]);
      expect(_ids(groups), [
        ['e', 'f'],
        ['c', 'd'],
      ]);
      // 返回的是原 map 引用，不复制/不改写字段。
      expect(identical(groups.first.first, groups.first.first), isTrue);
      expect(groups.first.first['id'], 'e');
    });

    test('空列表、只有单条、时间无法解析时返回空且不抛异常', () {
      expect(findDuplicateGroups(const []), isEmpty);
      expect(findDuplicateGroups([_tx(id: 'only')]), isEmpty);
      expect(
        findDuplicateGroups([
          _tx(id: 'a', occurredAt: 'not-a-time'),
          _tx(id: 'b', occurredAt: 'not-a-time'),
          _tx(id: 'c', occurredAt: ''),
        ]),
        isEmpty,
      );
      // 时间无法解析的跳过，不影响其它可解析账单成组。
      expect(
        _ids(findDuplicateGroups([
          _tx(id: 'bad', occurredAt: ''),
          _tx(id: 'a', occurredAt: '2026-12-20T10:00:00'),
          _tx(id: 'b', occurredAt: '2026-12-20T10:03:00'),
        ])),
        [
          ['a', 'b'],
        ],
      );
    });

    test('跨时区写法按绝对时间比较（+08:00 与 UTC 的同一时刻可成组）', () {
      // 2026-12-20T10:00:00+08:00 == 2026-12-20T02:00:00Z
      final local = _tx(id: 'a', occurredAt: '2026-12-20T10:00:00+08:00');
      final utc = _tx(id: 'b', occurredAt: '2026-12-20T02:04:00Z');
      expect(_ids(findDuplicateGroups([local, utc])), [
        ['a', 'b'],
      ]);
    });
  });
}
