// v2.2 P0：本机备份校验（纯 Dart SHA-256，不引入新依赖）。
//
// 规范（canonicalization）：
// - 备份载荷就是 `data` 这个 JSON 对象，写入文件时与读取时都用 `jsonEncode(data)`
//   编码（Dart 的 JSON 对象保持插入顺序，内容不变则编码字节完全一致）；
// - 校验和 = 对这段编码文本的 UTF-8 字节求 SHA-256 的十六进制小写值，同时记录
//   字节长度，读取时重算并比对，任何字段被改动/格式化都会失效；
// - 因此只对「已经构造好的 data Map」编码一次再求值，避免浮点格式/键顺序差异。

import 'dart:convert';
import 'dart:typed_data';

const List<int> _kSha256RoundConstants = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

int _rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xffffffff;

/// 标准 SHA-256：返回 32 字节摘要。
List<int> sha256Bytes(List<int> input) {
  var h0 = 0x6a09e667;
  var h1 = 0xbb67ae85;
  var h2 = 0x3c6ef372;
  var h3 = 0xa54ff53a;
  var h4 = 0x510e527f;
  var h5 = 0x9b05688c;
  var h6 = 0x1f83d9ab;
  var h7 = 0x5be0cd19;

  final inputLen = input.length;
  final bitLen = inputLen * 8;
  // 原始数据 + 0x80 + 8 字节长度，补零到 64 字节整数倍。
  final paddedLen = ((inputLen + 9 + 63) ~/ 64) * 64;
  final msg = Uint8List(paddedLen);
  msg.setRange(0, inputLen, input);
  msg[inputLen] = 0x80;
  // 64 位大端位长度（Dart VM int 为 64 位有符号整数；高位用除法取）。
  final hi = (bitLen ~/ 0x100000000) & 0xffffffff;
  final lo = bitLen & 0xffffffff;
  final lenBase = paddedLen - 8;
  msg[lenBase] = (hi >>> 24) & 0xff;
  msg[lenBase + 1] = (hi >>> 16) & 0xff;
  msg[lenBase + 2] = (hi >>> 8) & 0xff;
  msg[lenBase + 3] = hi & 0xff;
  msg[lenBase + 4] = (lo >>> 24) & 0xff;
  msg[lenBase + 5] = (lo >>> 16) & 0xff;
  msg[lenBase + 6] = (lo >>> 8) & 0xff;
  msg[lenBase + 7] = lo & 0xff;

  final w = List<int>.filled(64, 0);
  for (var offset = 0; offset < paddedLen; offset += 64) {
    for (var i = 0; i < 16; i++) {
      final j = offset + i * 4;
      w[i] =
          ((msg[j] << 24) |
              (msg[j + 1] << 16) |
              (msg[j + 2] << 8) |
              msg[j + 3]) &
          0xffffffff;
    }
    for (var i = 16; i < 64; i++) {
      final x = w[i - 15];
      final y = w[i - 2];
      final s0 = _rotr(x, 7) ^ _rotr(x, 18) ^ (x >>> 3);
      final s1 = _rotr(y, 17) ^ _rotr(y, 19) ^ (y >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }

    var a = h0;
    var b = h1;
    var c = h2;
    var d = h3;
    var e = h4;
    var f = h5;
    var g = h6;
    var h = h7;

    for (var i = 0; i < 64; i++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 =
          (h + s1 + ch + _kSha256RoundConstants[i] + w[i]) & 0xffffffff;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }

    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }

  final out = Uint8List(32);
  final words = <int>[h0, h1, h2, h3, h4, h5, h6, h7];
  for (var i = 0; i < 8; i++) {
    final v = words[i];
    out[i * 4] = (v >>> 24) & 0xff;
    out[i * 4 + 1] = (v >>> 16) & 0xff;
    out[i * 4 + 2] = (v >>> 8) & 0xff;
    out[i * 4 + 3] = v & 0xff;
  }
  return out;
}

/// 字节序列的 SHA-256 十六进制小写串。
String sha256HexBytes(List<int> bytes) {
  final digest = sha256Bytes(bytes);
  final sb = StringBuffer();
  for (final b in digest) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

/// UTF-8 文本的 SHA-256 十六进制小写串。
String sha256Hex(String input) => sha256HexBytes(utf8.encode(input));

/// 对备份数据载荷（已编码 JSON 文本）生成校验块：
/// `{algorithm: 'sha256', value: <hex>, bytes: <UTF-8 字节数>}`。
Map<String, dynamic> backupChecksumOfEncoded(String encodedData) {
  final bytes = utf8.encode(encodedData);
  return <String, dynamic>{
    'algorithm': 'sha256',
    'value': sha256HexBytes(bytes),
    'bytes': bytes.length,
  };
}

/// 对备份 data 对象求校验块：只编码一次，再对编码结果求 SHA-256。
Map<String, dynamic> backupChecksumForData(Map<String, dynamic> data) =>
    backupChecksumOfEncoded(jsonEncode(data));

/// 规范校验和（十六进制）：`sha256(jsonEncode(payload))`。
String backupChecksumCanonical(Map<String, dynamic> payload) =>
    sha256Hex(jsonEncode(payload));

/// 重新计算 data 的校验块并与记录的 [checksum] 比对（算法/值/字节长度）。
bool verifyBackupChecksum(Map<String, dynamic> data, Object? checksum) {
  if (checksum is! Map) return false;
  if (checksum['algorithm'] != 'sha256') return false;
  final actual = backupChecksumForData(data);
  if (actual['value'] != checksum['value']) return false;
  final recordedBytes = checksum['bytes'];
  if (recordedBytes is int && recordedBytes != actual['bytes']) return false;
  return true;
}
