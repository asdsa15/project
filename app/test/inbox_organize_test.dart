// 收集箱三态整理生命周期纯函数测试：推导 / 分桶 / 默认筛选 / 持久化补丁。
// 不依赖 Flutter，直接验证真实数据约定（organize_status + processed_at）。

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/inbox_organize.dart';

Map<String, dynamic> _row(
  String id, {
  Object? processedAt,
  String? organizeStatus,
}) => <String, dynamic>{
  'id': id,
  'content': '条目 $id',
  'processed_at': ?processedAt,
  kInboxOrganizeStatusKey: ?organizeStatus,
};

void main() {
  group('标签与取值', () {
    test('三种状态各有中文标签与持久化枚举值', () {
      expect(
        InboxOrganizeStatus.values.map(inboxOrganizeStatusLabel).toList(),
        <String>['待整理', '处理中', '已处理'],
      );
      expect(
        kInboxOrganizeStatusValues[InboxOrganizeStatus.pending],
        'pending',
      );
      expect(
        kInboxOrganizeStatusValues[InboxOrganizeStatus.processing],
        'processing',
      );
      expect(kInboxOrganizeStatusValues[InboxOrganizeStatus.done], 'done');
      expect(kInboxOrganizeStatusKey, 'organize_status');
    });
  });

  group('状态推导（兼容老数据）', () {
    test('没有 organize_status 时：processed_at 非空为已处理，否则待整理', () {
      expect(
        inboxOrganizeStatusOf(<String, dynamic>{
          'id': 'legacy-open',
          'processed_at': null,
        }),
        InboxOrganizeStatus.pending,
      );
      expect(
        inboxOrganizeStatusOf(<String, dynamic>{'id': 'legacy-null'}),
        InboxOrganizeStatus.pending,
      );
      expect(
        inboxOrganizeStatusOf(<String, dynamic>{
          'id': 'legacy-blank',
          'processed_at': '   ',
        }),
        InboxOrganizeStatus.pending,
      );
      expect(
        inboxOrganizeStatusOf(<String, dynamic>{
          'id': 'legacy-done',
          'processed_at': '2026-12-20T10:00:00.000Z',
        }),
        InboxOrganizeStatus.done,
      );
    });

    test('显式 pending / processing / done 分别归入对应状态', () {
      expect(
        inboxOrganizeStatusOf(_row('p', organizeStatus: 'pending')),
        InboxOrganizeStatus.pending,
      );
      expect(
        inboxOrganizeStatusOf(_row('r', organizeStatus: 'processing')),
        InboxOrganizeStatus.processing,
      );
      expect(
        inboxOrganizeStatusOf(_row('d', organizeStatus: 'done')),
        InboxOrganizeStatus.done,
      );
    });

    test('processed_at 是最终完成标记：旧客户端只写它也能把 processing 归为已处理', () {
      expect(
        inboxOrganizeStatusOf(
          _row(
            'mixed',
            organizeStatus: 'processing',
            processedAt: '2026-12-20T10:00:00.000Z',
          ),
        ),
        InboxOrganizeStatus.done,
      );
      expect(
        inboxOrganizeStatusOf(
          _row(
            'mixed-pending',
            organizeStatus: 'pending',
            processedAt: '2026-12-20T10:00:00.000Z',
          ),
        ),
        InboxOrganizeStatus.done,
      );
    });

    test('缺省 / 未知 / 大小写不符的 organize_status 回退为待整理', () {
      for (final raw in <Object?>[null, '', ' ', 'weird', 'PROCESSING', 1]) {
        expect(
          inboxOrganizeStatusOf(<String, dynamic>{
            'id': 'odd-$raw',
            kInboxOrganizeStatusKey: raw,
          }),
          InboxOrganizeStatus.pending,
          reason: 'organize_status=$raw',
        );
      }
    });

    test('字段值不是字符串（如数字时间戳）也能推导：非空即视为已处理', () {
      expect(
        inboxOrganizeStatusOf(<String, dynamic>{
          'id': 'weird',
          'processed_at': 0,
        }),
        InboxOrganizeStatus.done,
      );
      expect(
        inboxOrganizeStatusOf(<String, dynamic>{
          'id': 'weird2',
          'processed_at': 1700000000,
        }),
        InboxOrganizeStatus.done,
      );
    });
  });

  group('分桶：三条互斥且穷尽的桶', () {
    test('每条恰好属于一个桶，桶内保持原顺序，空桶也存在', () {
      final mixed = <Map<String, dynamic>>[
        _row('d1', processedAt: '2026-12-20T10:00:00.000Z'),
        _row('p1'),
        _row('r1', organizeStatus: 'processing'),
        _row('d2', organizeStatus: 'done'),
        _row('p2', organizeStatus: 'pending'),
        _row('mixed', organizeStatus: 'processing', processedAt: 'x'),
        _row('odd', organizeStatus: 'nonsense'),
      ];
      final buckets = partitionInboxItems(mixed);
      expect(buckets.keys.toSet(), InboxOrganizeStatus.values.toSet());
      expect(
        buckets[InboxOrganizeStatus.pending]!.map((e) => e['id']).toList(),
        <String>['p1', 'p2', 'odd'],
      );
      expect(
        buckets[InboxOrganizeStatus.processing]!.map((e) => e['id']).toList(),
        <String>['r1'],
      );
      expect(
        buckets[InboxOrganizeStatus.done]!.map((e) => e['id']).toList(),
        <String>['d1', 'd2', 'mixed'],
      );
      // 互斥 + 穷尽：条数与输入一致，且每个 id 只出现一次。
      final allIds = buckets.values
          .expand((list) => list)
          .map((e) => e['id'])
          .toList();
      expect(allIds.length, mixed.length);
      expect(allIds.toSet().length, mixed.length);
      expect(allIds.toSet(), mixed.map((e) => e['id']).toSet());
      // 桶内是原始条目引用，不改写顺序和内容。
      expect(buckets[InboxOrganizeStatus.pending]!.first['content'], '条目 p1');
    });

    test('空输入返回三个空桶；全为 pending 时处理中/已处理为空', () {
      final empty = partitionInboxItems(const <Map<String, dynamic>>[]);
      for (final status in InboxOrganizeStatus.values) {
        expect(empty[status], isEmpty);
      }
      final onlyPending = partitionInboxItems(<Map<String, dynamic>>[
        _row('a'),
        _row('b', organizeStatus: 'pending'),
      ]);
      expect(onlyPending[InboxOrganizeStatus.pending]!.length, 2);
      expect(onlyPending[InboxOrganizeStatus.processing], isEmpty);
      expect(onlyPending[InboxOrganizeStatus.done], isEmpty);
    });
  });

  group('默认筛选', () {
    test('待整理 → 处理中 → 已处理 的优先顺序', () {
      final all = <Map<String, dynamic>>[
        _row('d', processedAt: '2026-12-20T10:00:00.000Z'),
        _row('r', organizeStatus: 'processing'),
        _row('p'),
      ];
      expect(defaultInboxOrganizeFilter(all), InboxOrganizeStatus.pending);

      final noPending = all.where((e) => e['id'] != 'p').toList();
      expect(
        defaultInboxOrganizeFilter(noPending),
        InboxOrganizeStatus.processing,
      );

      final onlyDone = all.where((e) => e['id'] == 'd').toList();
      expect(defaultInboxOrganizeFilter(onlyDone), InboxOrganizeStatus.done);
    });

    test('空收集箱默认待整理；只有处理中时选处理中', () {
      expect(
        defaultInboxOrganizeFilter(const <Map<String, dynamic>>[]),
        InboxOrganizeStatus.pending,
      );
      expect(
        defaultInboxOrganizeFilter(<Map<String, dynamic>>[
          _row('r', organizeStatus: 'processing'),
        ]),
        InboxOrganizeStatus.processing,
      );
    });

    test('只要存在一条待整理（含老数据 / 非法值）就优先看待整理', () {
      expect(
        defaultInboxOrganizeFilter(<Map<String, dynamic>>[
          _row('d', organizeStatus: 'done'),
          _row('r', organizeStatus: 'processing'),
          _row('odd', organizeStatus: 'weird'),
        ]),
        InboxOrganizeStatus.pending,
      );
    });
  });

  group('持久化补丁', () {
    final fixedNow = DateTime.utc(2026, 12, 26, 12, 0, 0);

    test('待整理 / 处理中清空 processed_at，并写入 organize_status', () {
      final doneRow = _row(
        'x',
        organizeStatus: 'done',
        processedAt: '2026-12-20T10:00:00.000Z',
      );
      final toPending = inboxOrganizePatch(
        doneRow,
        InboxOrganizeStatus.pending,
      );
      expect(toPending[kInboxOrganizeStatusKey], 'pending');
      expect(toPending.containsKey('processed_at'), isTrue);
      expect(toPending['processed_at'], isNull);
      expect(toPending.containsKey('id'), isFalse);

      final toProcessing = inboxOrganizePatch(
        doneRow,
        InboxOrganizeStatus.processing,
      );
      expect(toProcessing[kInboxOrganizeStatusKey], 'processing');
      expect(toProcessing['processed_at'], isNull);

      // 合并回条目后推导为目标状态，不会残留旧完成标记。
      expect(
        inboxOrganizeStatusOf(<String, dynamic>{...doneRow, ...toPending}),
        InboxOrganizeStatus.pending,
      );
      expect(
        inboxOrganizeStatusOf(<String, dynamic>{...doneRow, ...toProcessing}),
        InboxOrganizeStatus.processing,
      );
    });

    test('已处理：已有 processed_at 保留，没有则补 UTC 时间', () {
      final legacy = _row('legacy');
      final patch = inboxOrganizePatch(
        legacy,
        InboxOrganizeStatus.done,
        now: fixedNow,
      );
      expect(patch[kInboxOrganizeStatusKey], 'done');
      expect(patch['processed_at'], '2026-12-26T12:00:00.000Z');
      expect((patch['processed_at'] as String).endsWith('Z'), isTrue);

      final already = _row('already', processedAt: '2026-12-20T10:00:00.000Z');
      final keep = inboxOrganizePatch(
        already,
        InboxOrganizeStatus.done,
        now: fixedNow,
      );
      expect(keep['processed_at'], '2026-12-20T10:00:00.000Z');
      expect(keep[kInboxOrganizeStatusKey], 'done');

      // 补丁不改写原条目。
      expect(legacy.containsKey('processed_at'), isFalse);
      expect(legacy.containsKey(kInboxOrganizeStatusKey), isFalse);
    });

    test('不传 now 时补的 processed_at 是合法的 UTC ISO 时间', () {
      final patch = inboxOrganizePatch(_row('x'), InboxOrganizeStatus.done);
      final parsed = DateTime.parse(patch['processed_at'] as String);
      expect(parsed.isUtc, isTrue);
      expect(
        parsed.difference(DateTime.now().toUtc()).abs().inMinutes,
        lessThan(2),
      );
    });

    test('完整生命周期：pending → processing → done → 重新整理 → pending', () {
      var row = _row('life', organizeStatus: 'pending');
      row = <String, dynamic>{
        ...row,
        ...inboxOrganizePatch(
          row,
          InboxOrganizeStatus.processing,
          now: fixedNow,
        ),
      };
      expect(inboxOrganizeStatusOf(row), InboxOrganizeStatus.processing);
      expect(row['processed_at'], isNull);

      row = <String, dynamic>{
        ...row,
        ...inboxOrganizePatch(row, InboxOrganizeStatus.done, now: fixedNow),
      };
      expect(inboxOrganizeStatusOf(row), InboxOrganizeStatus.done);
      expect(row['processed_at'], '2026-12-26T12:00:00.000Z');

      row = <String, dynamic>{
        ...row,
        ...inboxOrganizePatch(row, InboxOrganizeStatus.pending, now: fixedNow),
      };
      expect(inboxOrganizeStatusOf(row), InboxOrganizeStatus.pending);
      expect(row['processed_at'], isNull);
    });

    test('分桶结果与补丁后的推导一致：已处理移到 done 桶且从 pending 桶移出', () {
      final row = _row('move');
      final before = partitionInboxItems(<Map<String, dynamic>>[row]);
      expect(before[InboxOrganizeStatus.pending], hasLength(1));

      final patched = <String, dynamic>{
        ...row,
        ...inboxOrganizePatch(row, InboxOrganizeStatus.done, now: fixedNow),
      };
      final after = partitionInboxItems(<Map<String, dynamic>>[patched]);
      expect(after[InboxOrganizeStatus.pending], isEmpty);
      expect(after[InboxOrganizeStatus.done], hasLength(1));
      expect(after[InboxOrganizeStatus.processing], isEmpty);
    });
  });
}
