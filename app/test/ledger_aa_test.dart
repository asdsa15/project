import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/ledger_aa.dart';

/// 构造一笔账单。默认：u1（我）/ expense / 2026-12-10 12:00 本地时间 / 活跃。
Map<String, dynamic> _tx({
  required String id,
  String owner = 'u1',
  String type = 'expense',
  String occurredAt = '2026-12-10T12:00:00',
  Object? split,
  String? deletedAt,
  Object amount = 100,
}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': owner,
      'type': type,
      'amount': amount,
      'occurred_at': occurredAt,
      'deleted_at': deletedAt,
      'split_json': split == null
          ? null
          : (split is String ? split : jsonEncode(split)),
    };

void main() {
  group('aaSettlement 本月 AA 结算', () {
    const myId = 'u1';
    const myName = '张三';
    const month = '2026-12';

    test('只统计本人 & 当月 & 支出 & 活跃 & 有可解析分摊的账单', () {
      final result = aaSettlement(
        transactions: [
          // 计入：本人 12 月支出，小明应付 50
          _tx(id: 'ok', split: [
            {'name': '我', 'amount': 50},
            {'name': '小明', 'amount': 50},
          ]),
          // 非本人：排除
          _tx(id: 'otherOwner', owner: 'u2', split: [
            {'name': '小明', 'amount': 88},
          ]),
          // 收入：排除
          _tx(id: 'income', type: 'income', split: [
            {'name': '小明', 'amount': 66},
          ]),
          // 退款：排除（只认 expense）
          _tx(id: 'refund', type: 'refund', split: [
            {'name': '小明', 'amount': 44},
          ]),
          // 上月：排除
          _tx(
            id: 'lastMonth',
            occurredAt: '2026-11-30T23:59:59',
            split: [
              {'name': '小明', 'amount': 33},
            ],
          ),
          // 下月：排除
          _tx(
            id: 'nextMonth',
            occurredAt: '2027-01-01T00:00:00',
            split: [
              {'name': '小明', 'amount': 22},
            ],
          ),
          // 已删除：排除
          _tx(
            id: 'deleted',
            deletedAt: '2026-12-11T00:00:00',
            split: [
              {'name': '小红', 'amount': 11},
            ],
          ),
          // 没有分摊：排除
          _tx(id: 'noSplit'),
          // 空字符串分摊：排除
          _tx(id: 'emptySplit', split: ''),
        ],
        myId: myId,
        myName: myName,
        month: month,
      );
      expect(result, {'小明': 50.0});
    });

    test('排除分摊里名为「我」或本人姓名的行（含首尾空白），其余成员保留', () {
      final result = aaSettlement(
        transactions: [
          _tx(id: 't1', split: [
            {'name': '我', 'amount': 25},
            {'name': '张三', 'amount': 25},
            {'name': '  张三  ', 'amount': 10},
            {'name': '李四', 'amount': 20},
            {'name': '王五', 'amount': 20},
          ]),
        ],
        myId: myId,
        myName: myName,
        month: month,
      );
      expect(result, {'李四': 20.0, '王五': 20.0});
      // 名字两侧空白被 trim 后归并到同一个人。
      final trimmed = aaSettlement(
        transactions: [
          _tx(id: 't2', split: [
            {'name': ' 李四 ', 'amount': 12.5},
            {'name': '李四', 'amount': 7.5},
          ]),
        ],
        myId: myId,
        myName: myName,
        month: month,
      );
      expect(trimmed, {'李四': 20.0});
    });

    test('多笔账单按姓名累加；零额/负额/空名/非数字金额的行跳过', () {
      final result = aaSettlement(
        transactions: [
          _tx(id: 't1', split: [
            {'name': '小明', 'amount': 12.34},
            {'name': '小红', 'amount': 0},
            {'name': '小刚', 'amount': -5},
            {'name': '', 'amount': 30},
            {'name': '阿强', 'amount': 'abc'},
            {'name': '阿珍', 'amount': null},
          ]),
          _tx(id: 't2', occurredAt: '2026-12-31T23:59:00', split: [
            {'name': '小明', 'amount': 0.06},
            {'name': '小红', 'amount': 8.8},
          ]),
          // 已是 List 形态的分摊同样支持
          _tx(id: 't3', split: [
            {'name': '小明', 'amount': 5},
            {'name': '小红', 'amount': 1.2},
          ]),
        ],
        myId: myId,
        myName: myName,
        month: month,
      );
      // 12.34 + 0.06 + 5 = 17.40（按分累加，不受浮点误差影响）
      expect(result['小明'], 17.4);
      expect(result['小红'], 10.0);
      expect(result.keys, ['小明', '小红']);
    });

    test('split_json 损坏 / 结构不对 / 无有效项时整笔跳过，不影响其它账单', () {
      final result = aaSettlement(
        transactions: [
          _tx(id: 'badJson', split: 'not-json{{{'),
          _tx(id: 'notList', split: '{"name":"小明","amount":10}'),
          _tx(id: 'number', split: '123'),
          _tx(id: 'stringJson', split: '"hello"'),
          _tx(id: 'emptyList', split: '[]'),
          _tx(id: 'entriesNoAmount', split: '[{"name":"小明"}]'),
          _tx(id: 'entriesNotMap', split: '[1,2,"x"]'),
          _tx(id: 'good', split: [
            {'name': '小明', 'amount': 9},
          ]),
        ],
        myId: myId,
        myName: myName,
        month: month,
      );
      expect(result, {'小明': 9.0});
    });

    test('无分摊、空交易、myId 为空或月份非法时返回空 Map', () {
      expect(
        aaSettlement(
          transactions: [_tx(id: 'a'), _tx(id: 'b', split: null)],
          myId: myId,
          myName: myName,
          month: month,
        ),
        isEmpty,
      );
      expect(
        aaSettlement(
          transactions: const [],
          myId: myId,
          myName: myName,
          month: month,
        ),
        isEmpty,
      );
      expect(
        aaSettlement(
          transactions: [
            _tx(id: 'a', split: [
              {'name': '小明', 'amount': 10},
            ]),
          ],
          myId: '',
          myName: myName,
          month: month,
        ),
        isEmpty,
      );
      expect(
        aaSettlement(
          transactions: [
            _tx(id: 'a', split: [
              {'name': '小明', 'amount': 10},
            ]),
          ],
          myId: myId,
          myName: myName,
          month: '2026-13-99',
        ),
        isEmpty,
      );
    });

    test('结果按金额降序返回，只包含金额大于 0 的人', () {
      final result = aaSettlement(
        transactions: [
          _tx(id: 't1', split: [
            {'name': '小明', 'amount': 30},
            {'name': '小红', 'amount': 50},
            {'name': '小刚', 'amount': 10},
            {'name': '小美', 'amount': 0},
          ]),
        ],
        myId: myId,
        myName: myName,
        month: month,
      );
      expect(result.keys.toList(), ['小红', '小明', '小刚']);
      expect(result.values.toList(), [50.0, 30.0, 10.0]);
      expect(result.containsKey('小美'), isFalse);
      expect(result.isEmpty, isFalse);
    });

    test('本月第一天 00:00 计入、跨年月份不混；不修改入参', () {
      final tx = _tx(
        id: 'firstSecond',
        occurredAt: '2026-12-01T00:00:00',
        split: [
          {'name': '小明', 'amount': 10},
        ],
      );
      final tx2 = _tx(
        id: 'before',
        occurredAt: '2026-11-30T23:59:59',
        split: [
          {'name': '小明', 'amount': 10},
        ],
      );
      final input = [tx, tx2];
      final result = aaSettlement(
        transactions: input,
        myId: myId,
        myName: myName,
        month: month,
      );
      expect(result, {'小明': 10.0});
      expect(input.length, 2);
      expect(tx['split_json'], isA<String>());
    });
  });
}
