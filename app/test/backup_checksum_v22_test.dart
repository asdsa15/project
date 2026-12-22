// v2.2 P0：纯 Dart SHA-256 与备份校验块测试（已知向量 + 篡改检测）。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/backup_checksum.dart';

void main() {
  group('SHA-256 已知向量', () {
    test('空字符串与 "abc"', () {
      expect(
        sha256Hex(''),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        sha256Hex('abc'),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });

    test('多块（56 字节与 112 字节 NIST 向量）', () {
      // 56 字节：补位跨块（2 块）
      expect(
        sha256Hex('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
      // 112 字节：2 块
      expect(
        sha256Hex(
          'abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmno'
          'ijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu',
        ),
        'cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1',
      );
      // 经典短句（UTF-8 单块内）
      expect(
        sha256Hex('The quick brown fox jumps over the lazy dog'),
        'd7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592',
      );
    });

    test('UTF-8 中文与字节版一致；百万 a（跨多块）', () {
      const text = '生活操作系统 LifeOS 备份校验';
      expect(sha256Hex(text), sha256HexBytes(utf8.encode(text)));
      expect(sha256HexBytes(utf8.encode(text)), hasLength(64));
      // 1,000,000 个 'a' 的标准向量（15625 块）
      final millionA = 'a' * 1000000;
      expect(
        sha256Hex(millionA),
        'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0',
      );
    });
  });

  group('备份校验块', () {
    test('校验块记录算法/值/字节数，重算可验证，篡改任一字段失效', () {
      final data = <String, dynamic>{
        'format': 'lifeos_local_backup',
        'format_version': 1,
        'settings': <String, dynamic>{'theme_key': 'blue', 'font_scale': 1.0},
        'outbox': <dynamic>[
          <String, dynamic>{'resource': 'todos', 'id': 't1'},
        ],
      };
      final checksum = backupChecksumForData(data);
      expect(checksum['algorithm'], 'sha256');
      expect(checksum['value'], hasLength(64));
      expect(checksum['bytes'], utf8.encode(jsonEncode(data)).length);
      expect(verifyBackupChecksum(data, checksum), isTrue);

      // 规范化校验和与编码结果一致
      expect(backupChecksumCanonical(data), checksum['value']);

      // 修改任意字段 → 校验失败
      final tampered = <String, dynamic>{
        ...data,
        'settings': <String, dynamic>{'theme_key': 'rose', 'font_scale': 1.0},
      };
      expect(verifyBackupChecksum(tampered, checksum), isFalse);

      // 非 sha256 算法 / 缺字段拒绝
      expect(
        verifyBackupChecksum(data, <String, dynamic>{
          'algorithm': 'md5',
          'value': checksum['value'],
          'bytes': checksum['bytes'],
        }),
        isFalse,
      );
      expect(verifyBackupChecksum(data, null), isFalse);
      expect(
        verifyBackupChecksum(data, <String, dynamic>{
          'algorithm': 'sha256',
          'value': checksum['value'],
          'bytes': (checksum['bytes'] as int) + 1,
        }),
        isFalse,
      );
    });

    test('重新解码再编码（JSON 往返）后校验仍通过', () {
      final data = <String, dynamic>{
        'a': 1,
        'b': '中文',
        'c': <dynamic>[1, 2, 3],
        'd': <String, dynamic>{'x': null, 'y': false},
        'z': 0.5,
      };
      final checksum = backupChecksumOfEncoded(jsonEncode(data));
      final roundTrip = jsonDecode(jsonEncode(data)) as Map<String, dynamic>;
      expect(verifyBackupChecksum(roundTrip, checksum), isTrue);
    });
  });
}
