import 'package:flutter_test/flutter_test.dart';

import 'package:lifeos_app/features/pickup_cards/pickup_cards_models.dart';

void main() {
  test('客户端凭证扫描覆盖关键词、换行空白、全角、手机号、编码和长数字', () {
    final unsafe = <String>[
      '取件码为：1234',
      '取 件 码 8-2-3018',
      '凭码 AB-12',
      '取件密码 8888',
      '取货号 9-9-9',
      '联系电话 13800138000',
      '手机号：138 0013 8000',
      '+86 138-0013-8000',
      '单号 SF1234567890',
      '12345678',
      '１３８００１３８０００',
      'A-12-3',
      'A1B2C3D4',
      '包裹 1234 号柜',
    ];
    for (final value in unsafe) {
      expect(containsPickupCredential(value), isTrue, reason: value);
    }
    final safe = <String>[
      '妈妈的水果',
      '东门菜鸟驿站',
      '请放门口，谢谢',
      '晚上八点前取',
      '小区 3 号柜',
    ];
    for (final value in safe) {
      expect(containsPickupCredential(value), isFalse, reason: value);
    }
  });

  test('共享投影和发起备注校验不放过凭证', () {
    expect(safeSharedTitle('取件码 123456 的包裹'), '代取包裹');
    expect(safeSharedTitle('妈妈的水果'), '妈妈的水果');
    expect(safeSharedStation('菜鸟驿站 8-2-3018'), isNull);
    expect(safeSharedStation('东门驿站'), '东门驿站');
    expect(safeSharedNote('取件码为：1234'), isNull);
    expect(safeSharedNote('请放门口，谢谢'), '请放门口，谢谢');
    expect(pickupNoteProblem('取件码为：1234'), isNotNull);
    expect(pickupNoteProblem('手机号 13800138000'), isNotNull);
    expect(pickupNoteProblem('请放门口，谢谢'), isNull);
    expect(pickupNoteProblem(''), isNull);
  });

  test('PickupCard 解析与动作可用性', () {
    PickupCard build({required String status, required bool isOwner}) {
      return PickupCard.fromJson(<String, dynamic>{
        'id': 'c1',
        'owner_id': 'me',
        'owner_name': '我',
        'assignee_id': status == 'open' ? null : 'other',
        'assignee_name': status == 'open' ? null : '妈妈',
        'title': '妈妈的水果',
        'station': '东门驿站',
        'pickup_by': '2030-01-01T12:00:00.000Z',
        'note': '请放门口',
        'status': status,
        'version': 3,
        'close_reason': status == 'closed' ? 'owner_confirmed' : null,
        'is_owner': isOwner,
        'is_assignee': false,
        'can_accept': !isOwner && status == 'open',
        'can_feedback': false,
        'can_owner_act': isOwner && status != 'closed',
        'can_urge': isOwner && status != 'closed',
        'reminders_for_me': <dynamic>[],
        'reminders': <dynamic>[],
        'owner_context': isOwner
            ? <String, dynamic>{
                'package_id': 'p1',
                'package_status': 'pickup',
                'package_exists': true,
                'logistics_state': 'pickup',
              }
            : null,
        'owner_check_required': false,
      });
    }

    expect(pickupStatusLabel(build(status: 'open', isOwner: false)), '待接手');
    expect(pickupStatusLabel(build(status: 'accepted', isOwner: true)), '已接手');
    expect(pickupStatusLabel(build(status: 'picked_up', isOwner: true)), '待确认取件');
    expect(pickupStatusLabel(build(status: 'picked_up', isOwner: false)), '已取件');
    expect(pickupStatusLabel(build(status: 'closed', isOwner: true)), '已确认');
    expect(pickupStatusLabel(build(status: 'withdrawn', isOwner: true)), '已撤回');
    expect(pickupStatusLabel(build(status: 'expired', isOwner: true)), '已过期');
    final ownerPicked = build(status: 'picked_up', isOwner: true);
    expect(ownerPicked.showOwnerConfirm, isTrue);
    expect(ownerPicked.showOwnerUrge, isTrue);
    expect(ownerPicked.version, 3);
    expect(ownerPicked.ownerContext?.packageExists, isTrue);
    expect(build(status: 'open', isOwner: false).showAccept, isTrue);
    expect(build(status: 'accepted', isOwner: false).showFeedback, isFalse);
    expect(build(status: 'closed', isOwner: true).hasAnyAction, isFalse);
  });

  test('安全文案不把带凭证的旧卡原样展示', () {
    final card = PickupCard.fromJson(<String, dynamic>{
      'id': 'c2',
      'owner_id': 'me',
      'title': '取件码 123456',
      'station': '东门驿站 123456',
      'note': '手机号 13800138000',
      'status': 'open',
      'version': 1,
      'is_owner': true,
    });
    expect(card.displayTitle, '代取包裹');
    expect(card.displayStation, isNull);
    expect(card.displayNote, isNull);
  });
}
