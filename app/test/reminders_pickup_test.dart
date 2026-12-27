import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/reminders.dart';

const _me = 'm1';
const _other = 'm2';
const _third = 'm3';

final _now = DateTime(2026, 12, 27, 9, 30);

Map<String, dynamic> _card({
  String id = 'c1',
  String status = 'accepted',
  String owner = _other,
  String? assignee = _me,
  String? packageId = 'p1',
  String createdAt = '2026-12-27T08:00:00',
  String? acceptedAt = '2026-12-26T15:00:00',
  String? pickedUpAt = '2026-12-26T15:00:00',
  List<Map<String, dynamic>> reminders = const [],
  List<Map<String, dynamic>> remindersForMe = const [],
  Map<String, dynamic>? ownerContext,
}) {
  return <String, dynamic>{
    'id': id,
    'status': status,
    'owner_id': owner,
    if (assignee != null) 'assignee_id': assignee,
    'created_at': createdAt,
    if (acceptedAt != null) 'accepted_at': acceptedAt,
    if (pickedUpAt != null) 'picked_up_at': pickedUpAt,
    'reminders': reminders,
    'reminders_for_me': remindersForMe,
    'owner_context':
        ownerContext ??
        <String, dynamic>{
          'package_id': packageId,
          if (packageId != null) 'package': {'id': packageId},
        },
  };
}

Map<String, dynamic> _todoPackage(String id) => {'id': id, 'status': 'pickup'};

Map<String, dynamic> _urge({
  String id = 'r-urge',
  String stage = 'accepted',
  String? target = _me,
  String createdAt = '2026-12-27T09:20:00',
  bool? pending = true,
}) {
  return <String, dynamic>{
    'id': id,
    'stage': stage,
    'reason': 'urge',
    'target_member_id': target,
    'created_at': createdAt,
    if (pending != null) 'pending': pending,
    'cancelled_at': null,
  };
}

Map<String, dynamic> _feedback({
  String id = 'r-fb',
  String stage = 'accepted',
  String target = _me,
}) {
  return <String, dynamic>{
    'id': id,
    'stage': stage,
    'reason': 'pickup_feedback',
    'target_member_id': target,
    'created_at': '2026-12-27T09:00:00',
    'pending': true,
    'cancelled_at': null,
  };
}

List<Map<String, dynamic>> _plan({
  required Map<String, List<Map<String, dynamic>>> data,
  String member = _me,
  Set<String>? enabled,
  String quiet = '22:00-08:00',
  DateTime? now,
}) {
  return planReminders(
    now ?? _now,
    enabled ?? const {'packages'},
    quiet,
    data,
    member,
    member == _me ? '我' : '家人',
  );
}

Iterable<Map<String, dynamic>> _cardEntries(List<Map<String, dynamic>> plan) =>
    plan.where((e) => (e['key'] ?? '').toString().startsWith('packages-card-'));

Iterable<Map<String, dynamic>> _urgeEntries(List<Map<String, dynamic>> plan) =>
    plan.where((e) => (e['key'] ?? '').toString().startsWith('packages-urge-'));

void main() {
  group('包裹待取与家庭代取卡合并', () {
    test('同一包裹：待取包裹提醒 + 已接手代取卡，对同一成员只留一条普通提醒', () {
      final data = <String, List<Map<String, dynamic>>>{
        'packages': [_todoPackage('p1')],
        'pickup_cards': [
          _card(
            status: 'accepted',
            assignee: _me,
            owner: _other,
            packageId: 'p1',
            reminders: [
              _feedback(id: 'fb-accepted', stage: 'accepted', target: _me),
            ],
            remindersForMe: [
              _feedback(id: 'fb-accepted', stage: 'accepted', target: _me),
            ],
          ),
        ],
      };

      // 接手人：旧包裹提醒让位给代取卡，只有一条。
      final mine = _plan(data: data);
      expect(mine, hasLength(1));
      expect(mine.single['key'], 'packages-card-c1-accepted');
      expect(mine.single['title'], '家庭代取');
      expect(mine.single['pickup_stage'], 'accepted');
      expect(mine.single['pickup_card_id'], 'c1');
      expect(mine.where((e) => e['title'] == '待取快递'), isEmpty);

      // 货主：已接手阶段不重复给自己排代取卡提醒，保留包裹待取一条。
      final owners = _plan(data: data, member: _other);
      expect(owners.map((e) => e['key']), ['packages-p1-pickup']);
      expect(_cardEntries(owners), isEmpty);
    });

    test('待接手（open）阶段：可接手的家人收到代取卡提醒，货主保留包裹待取提醒', () {
      final data = <String, List<Map<String, dynamic>>>{
        'packages': [_todoPackage('p1')],
        'pickup_cards': [
          _card(
            status: 'open',
            assignee: null,
            owner: _other,
            packageId: 'p1',
            acceptedAt: null,
            pickedUpAt: null,
          ),
        ],
      };
      final mine = _plan(data: data);
      expect(_cardEntries(mine), hasLength(1));
      expect(mine.single['key'], 'packages-card-c1-open');
      expect(mine.single['body'], contains('待接手'));
      expect(
        DateTime.fromMillisecondsSinceEpoch(mine.single['at'] as int),
        DateTime(2026, 12, 27, 18),
      );

      final owners = _plan(data: data, member: _other);
      expect(owners.map((e) => e['key']), ['packages-p1-pickup']);

      // open 卡由全家可接手成员共同看到：第三位非货主家人也会收到待接手提醒。
      final third = _plan(
        data: <String, List<Map<String, dynamic>>>{
          'pickup_cards': data['pickup_cards']!,
        },
        member: _third,
      );
      expect(third, hasLength(1));
      expect(third.single['key'], 'packages-card-c1-open');
    });

    test('已取件（picked_up）阶段：只提醒货主确认，包裹待取不再叠加', () {
      final data = <String, List<Map<String, dynamic>>>{
        'packages': [_todoPackage('p1')],
        'pickup_cards': [
          _card(
            status: 'picked_up',
            assignee: _other,
            owner: _me,
            packageId: 'p1',
            pickedUpAt: '2026-12-26T15:00:00',
          ),
        ],
      };
      final mine = _plan(data: data);
      expect(mine, hasLength(1));
      expect(mine.single['key'], 'packages-card-c1-picked_up');
      expect(mine.single['pickup_stage'], 'picked_up');
      expect(mine.single['body'], contains('确认完成'));

      // 接手人取件后不再收到普通代取提醒。
      expect(
        _plan(data: data, member: _other).where((e) => e['title'] == '家庭代取'),
        isEmpty,
      );
    });

    test('不同包裹、不同阶段不合并；同一包裹的两张不同阶段卡也不互相覆盖', () {
      final data = <String, List<Map<String, dynamic>>>{
        'packages': [_todoPackage('p1')],
        'pickup_cards': [
          _card(id: 'c1', status: 'accepted', packageId: 'p1'),
          _card(
            id: 'c2',
            status: 'accepted',
            owner: _me,
            assignee: _other,
            packageId: 'p1',
            acceptedAt: '2026-12-26T10:00:00',
          ),
          _card(
            id: 'c3',
            status: 'picked_up',
            owner: _me,
            assignee: _other,
            packageId: 'p1',
            pickedUpAt: '2026-12-26T12:00:00',
          ),
        ],
      };
      final mine = _plan(data: data);
      final keys = _cardEntries(mine).map((e) => e['key']).toList();
      expect(
        keys,
        containsAll(<String>[
          'packages-card-c1-accepted',
          'packages-card-c3-picked_up',
        ]),
      );
      expect(keys, hasLength(2));
      // 不同卡 id 各自一条。
      final other = _plan(data: data, member: _other);
      expect(_cardEntries(other).map((e) => e['key']), [
        'packages-card-c2-accepted',
      ]);
    });
  });

  group('普通提醒去重与手动催取', () {
    test('同一阶段重复的服务端提醒行、重复卡片不产生重复普通提醒', () {
      final card = _card(
        status: 'accepted',
        reminders: [
          _feedback(id: 'fb-1', stage: 'accepted'),
          _feedback(id: 'fb-2', stage: 'accepted'),
          _urge(id: 'u-1', stage: 'accepted'),
          _urge(id: 'u-2', stage: 'accepted'),
        ],
        remindersForMe: [_urge(id: 'u-1', stage: 'accepted')],
      );
      final data = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [_card(status: 'accepted'), card],
      };
      final plan = _plan(data: data);
      expect(_cardEntries(plan), hasLength(1));
      expect(_cardEntries(plan).single['key'], 'packages-card-c1-accepted');
      // 同一张卡对同一成员最多一条手动催取。
      expect(_urgeEntries(plan), hasLength(1));
    });

    test('手动催取单独成条，不占用普通提醒名额，也不被当作普通阶段提醒', () {
      final data = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [
          _card(
            status: 'accepted',
            reminders: [_urge(id: 'u-1', stage: 'accepted')],
          ),
        ],
      };
      final plan = _plan(data: data);
      expect(plan, hasLength(2));
      final ordinary = _cardEntries(plan).single;
      final urge = _urgeEntries(plan).single;
      expect(ordinary['pickup_stage'], 'accepted');
      expect(ordinary.containsKey('manual_urge'), isFalse);
      expect(urge['manual_urge'], isTrue);
      expect(urge['key'], 'packages-urge-c1-$_me');
      expect(urge['body'], contains('提醒你尽快处理'));
      expect(
        DateTime.fromMillisecondsSinceEpoch(urge['at'] as int).isAfter(_now),
        isTrue,
      );
    });

    test('催取目标成员隔离：不提醒货主和第三人，已读的催取不再排程', () {
      final data = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [
          _card(
            status: 'accepted',
            owner: _other,
            assignee: _me,
            reminders: [
              _urge(id: 'u-1', stage: 'accepted', target: _me, pending: true),
            ],
          ),
        ],
      };
      expect(_urgeEntries(_plan(data: data)), hasLength(1));
      expect(_urgeEntries(_plan(data: data, member: _other)), isEmpty);
      expect(_urgeEntries(_plan(data: data, member: _third)), isEmpty);

      // 进入详情已读后（pending=false）催取消失，但普通阶段提醒仍在。
      final seen = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [
          _card(
            status: 'accepted',
            reminders: [
              _urge(id: 'u-1', stage: 'accepted', target: _me, pending: false),
            ],
          ),
        ],
      };
      final afterRead = _plan(data: seen);
      expect(_urgeEntries(afterRead), isEmpty);
      expect(_cardEntries(afterRead), hasLength(1));
    });

    test('open 阶段未指定接手人时的催取提醒所有非货主家人，不提醒货主', () {
      final data = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [
          _card(
            status: 'open',
            owner: _other,
            assignee: null,
            acceptedAt: null,
            pickedUpAt: null,
            reminders: [_urge(stage: 'open', target: null)],
            remindersForMe: [_urge(stage: 'open', target: null)],
          ),
        ],
      };
      expect(_urgeEntries(_plan(data: data)), hasLength(1));
      expect(_urgeEntries(_plan(data: data, member: _third)), hasLength(1));
      expect(_urgeEntries(_plan(data: data, member: _other)), isEmpty);
    });

    test('上一位接手人的 accepted 提醒不会出现在新接手人视角', () {
      final data = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [
          _card(
            status: 'accepted',
            owner: _other,
            assignee: _me,
            reminders: [_urge(id: 'u-old', stage: 'accepted', target: _third)],
          ),
        ],
      };
      final mine = _plan(data: data);
      expect(_cardEntries(mine), hasLength(1));
      expect(_urgeEntries(mine), isEmpty);
    });
  });

  group('终态、安静时段与既有提醒', () {
    test('已完成/关闭/撤回/过期/取消/已删除的卡不产生提醒（旧提醒随替换取消）', () {
      for (final status in const [
        'completed',
        'closed',
        'withdrawn',
        'expired',
        'cancelled',
      ]) {
        final data = <String, List<Map<String, dynamic>>>{
          'pickup_cards': [
            _card(
              id: 'c-$status',
              status: status,
              reminders: [_urge(id: 'u-$status', stage: status)],
            ),
          ],
        };
        expect(_plan(data: data), isEmpty, reason: 'status=$status');
      }
      final deleted = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [
          <String, dynamic>{
            ..._card(status: 'accepted'),
            'deleted_at': '2026-12-27T09:00:00',
          },
        ],
      };
      expect(_plan(data: deleted), isEmpty);
      // 终态的旧提醒不会回退成旧包裹提醒；包裹本身的待取仍由包裹列表决定。
      expect(
        _plan(
          data: {
            'packages': [_todoPackage('p1')],
            'pickup_cards': [_card(status: 'completed')],
          },
        ).map((e) => e['key']),
        ['packages-p1-pickup'],
      );
    });

    test('安静时段顺延：普通提醒时间后移且 key 稳定，不额外叠加', () {
      final open = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [
          _card(
            status: 'open',
            owner: _other,
            assignee: null,
            acceptedAt: null,
            pickedUpAt: null,
          ),
        ],
      };
      final plan = _plan(data: open, quiet: '17:00-20:00');
      expect(plan, hasLength(1));
      expect(plan.single['key'], 'packages-card-c1-open');
      expect(plan.single['shifted_by_quiet_hours'], isTrue);
      expect(
        DateTime.fromMillisecondsSinceEpoch(plan.single['at'] as int),
        DateTime(2026, 12, 27, 20),
      );

      // 同一张卡在同一安静时段内多次生成计划：key 相同、只有一条。
      final again = _plan(
        data: open,
        quiet: '17:00-20:00',
        now: DateTime(2026, 12, 27, 18, 30),
      );
      expect(again, hasLength(1));
      expect(again.single['key'], 'packages-card-c1-open');

      // 已接手阶段 10:00 落入安静时段顺延到 11:00，key 仍按卡+阶段。
      final accepted = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [_card(status: 'accepted')],
      };
      final shiftedAccepted = _plan(
        data: accepted,
        quiet: '09:00-11:00',
        now: DateTime(2026, 12, 27, 9, 30),
      );
      expect(shiftedAccepted.single['key'], 'packages-card-c1-accepted');
      expect(
        DateTime.fromMillisecondsSinceEpoch(
          shiftedAccepted.single['at'] as int,
        ),
        DateTime(2026, 12, 27, 11),
      );
    });

    test('催取在安静时段同样顺延到结束时刻', () {
      final data = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [
          _card(
            status: 'accepted',
            reminders: [
              _urge(
                stage: 'accepted',
                target: _me,
                createdAt: '2026-12-27T22:50:00',
              ),
            ],
          ),
        ],
      };
      final plan = _plan(data: data, now: DateTime(2026, 12, 27, 23, 0));
      final urge = _urgeEntries(plan).single;
      expect(urge['shifted_by_quiet_hours'], isTrue);
      expect(
        DateTime.fromMillisecondsSinceEpoch(urge['at'] as int),
        DateTime(2026, 12, 28, 8),
      );
    });

    test('待核对账单提醒不受代取卡合并影响，始终独立保留', () {
      final now = DateTime(2026, 12, 27, 9, 30);
      final data = <String, List<Map<String, dynamic>>>{
        'packages': [_todoPackage('p1')],
        'pickup_cards': [_card(status: 'accepted', packageId: 'p1')],
        'pending_reviews': [
          {'id': 't1', 'occurred_at': '2026-12-26T10:00:00'},
        ],
      };
      final plan = _plan(data: data);
      // 旧的包裹待取提醒已被代取卡合并，只剩一张卡的普通提醒。
      expect(plan.where((e) => e['title'] == '待取快递'), isEmpty);
      expect(_cardEntries(plan), hasLength(1));
      expect(_cardEntries(plan).single['key'], 'packages-card-c1-accepted');
      final reviews = plan.where((e) => e['title'] == '核对账单').toList();
      expect(reviews, hasLength(7));
      expect(reviews.first['key'], 'pending-review-2026-12-27');
      expect(
        DateTime.fromMillisecondsSinceEpoch(reviews.first['at'] as int),
        DateTime(2026, 12, 27, 20, 30),
      );
      expect(
        DateTime.fromMillisecondsSinceEpoch(reviews.first['at'] as int)
            .isAfter(now),
        isTrue,
      );
    });

    test('未开启 packages 通知时不排代取卡普通/催取提醒，但账单提醒仍在', () {
      final data = <String, List<Map<String, dynamic>>>{
        'pickup_cards': [
          _card(
            status: 'accepted',
            reminders: [_urge(stage: 'accepted', target: _me)],
          ),
        ],
        'pending_reviews': [
          {'id': 't1', 'occurred_at': '2026-12-26T10:00:00'},
        ],
      };
      final plan = _plan(data: data, enabled: <String>{});
      expect(plan.where((e) => e['title'] == '家庭代取'), isEmpty);
      expect(plan.where((e) => e['title'] == '核对账单'), hasLength(7));
    });
  });
}
