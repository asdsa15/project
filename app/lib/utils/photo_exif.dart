// 照片 EXIF 最小解析（足迹「相册回填」用）：只取 GPS 经纬度与拍摄时间。
//
// 纯 Dart、自写解析，不引入新依赖：扫 JPEG 的 APP1 Exif 段，解析 TIFF 头
// （II 小端 / MM 大端双字节序）、IFD0、ExifIFD 与 GPSIFD。
// 只需要文件头字节即可（调用方读前 256KB），不需要整张原图进内存。
//
// 容错口径：非 JPEG、截断、结构损坏一律返回空 [PhotoExif]，绝不抛异常；
// 单个标签的值损坏只跳过该标签，不连带丢掉其它已解析字段。
// HEIC / PNG 本期不解析 EXIF（如实返回空，UI 侧走手动选城市）。

import 'dart:typed_data';

/// 一张照片解析出的 EXIF 信息（字段都可能为空）。
class PhotoExif {
  final double? lat;
  final double? lng;
  final DateTime? takenAt;

  const PhotoExif({this.lat, this.lng, this.takenAt});

  bool get hasGps => lat != null && lng != null;
}

/// 解析 JPEG 字节（可以只是文件头一段）的 EXIF GPS 与拍摄时间。
///
/// 拍摄时间优先 ExifIFD 的 DateTimeOriginal(0x9003)，其次
/// DateTimeDigitized(0x9004)，最后 IFD0 的 DateTime(0x0132)。
/// 南纬 / 西经返回负值。任何异常都返回空 [PhotoExif]。
PhotoExif parsePhotoExif(Uint8List bytes) {
  try {
    final tiffStart = _findExifTiffStart(bytes);
    if (tiffStart == null) return const PhotoExif();
    return _parseTiff(bytes, tiffStart);
  } catch (_) {
    return const PhotoExif();
  }
}

/// 扫 JPEG 段，找到 APP1「Exif\0\0」段，返回 TIFF 头在 [bytes] 中的偏移。
/// 不是 JPEG、段结构截断、或先遇到 SOS/EOI 都返回 null。
int? _findExifTiffStart(Uint8List bytes) {
  if (bytes.length < 4) return null;
  // SOI
  if (bytes[0] != 0xFF || bytes[1] != 0xD8) return null;
  var pos = 2;
  while (pos + 4 <= bytes.length) {
    // 段标记：0xFF + 标记字节（允许填充的连续 0xFF）
    if (bytes[pos] != 0xFF) return null;
    var markerPos = pos + 1;
    while (markerPos < bytes.length && bytes[markerPos] == 0xFF) {
      markerPos++;
    }
    if (markerPos >= bytes.length) return null;
    final marker = bytes[markerPos];
    pos = markerPos + 1;
    // 无长度字段的独立标记：SOI(D8) / EOI(D9) / TEM(01) / RSTn(D0-D7)
    if (marker == 0xD9) return null; // EOI：后面没有元数据了
    if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD8)) continue;
    // SOS(DA)：图像数据开始，EXIF 段只会出现在它之前
    if (marker == 0xDA) return null;
    if (pos + 2 > bytes.length) return null;
    final segmentLength = (bytes[pos] << 8) | bytes[pos + 1];
    // 长度含自身 2 字节；小于 2 或超出已读字节都视为截断/损坏
    if (segmentLength < 2 || pos + segmentLength > bytes.length) {
      return null;
    }
    final dataStart = pos + 2;
    final dataLength = segmentLength - 2;
    if (marker == 0xE1 && dataLength >= 6) {
      // APP1：区分 Exif 与 XMP（XMP 也是 APP1，要跳过继续找）
      if (bytes[dataStart] == 0x45 && // E
          bytes[dataStart + 1] == 0x78 && // x
          bytes[dataStart + 2] == 0x69 && // i
          bytes[dataStart + 3] == 0x66 && // f
          bytes[dataStart + 4] == 0x00 &&
          bytes[dataStart + 5] == 0x00) {
        return dataStart + 6;
      }
    }
    pos += segmentLength;
  }
  return null;
}

/// TIFF 结构读取器：所有偏移都相对于 TIFF 头，越界抛 [FormatException]，
/// 由 [parsePhotoExif] 统一兜底（单个标签读取处会先自行捕获跳过）。
class _TiffReader {
  _TiffReader(this.bytes, this.base, this.endian);

  final Uint8List bytes;

  /// TIFF 头在 [bytes] 中的偏移。
  final int base;
  final Endian endian;

  int get length => bytes.length - base;

  void _check(int offset, int size) {
    if (offset < 0 || size < 0 || offset + size > length) {
      throw const FormatException('tiff offset out of range');
    }
  }

  int u16(int offset) {
    _check(offset, 2);
    return ByteData.sublistView(
      bytes,
      base + offset,
      base + offset + 2,
    ).getUint16(0, endian);
  }

  int u32(int offset) {
    _check(offset, 4);
    return ByteData.sublistView(
      bytes,
      base + offset,
      base + offset + 4,
    ).getUint32(0, endian);
  }

  Uint8List slice(int offset, int size) {
    _check(offset, size);
    return Uint8List.sublistView(bytes, base + offset, base + offset + size);
  }
}

/// 一个 IFD 条目（tag / type / count / 值所在位置）。
class _IfdEntry {
  const _IfdEntry(this.tag, this.type, this.count, this.valueOffset);

  final int tag;
  final int type;
  final int count;

  /// 值数据的 TIFF 相对偏移（内联值时指向条目内的 4 字节字段本身）。
  final int valueOffset;
}

/// TIFF 字段类型 → 单个元素字节数；未知类型返回 0。
int _typeSize(int type) {
  switch (type) {
    case 1: // BYTE
    case 2: // ASCII
    case 6: // SBYTE
    case 7: // UNDEFINED
      return 1;
    case 3: // SHORT
    case 8: // SSHORT
      return 2;
    case 4: // LONG
    case 9: // SLONG
    case 11: // FLOAT
      return 4;
    case 5: // RATIONAL
    case 10: // SRATIONAL
    case 12: // DOUBLE
      return 8;
    default:
      return 0;
  }
}

/// 读一个 IFD 的全部条目。条目数异常大（损坏数据）时直接抛错，
/// 避免按假计数越界乱读。
Map<int, _IfdEntry> _readIfd(_TiffReader tiff, int ifdOffset) {
  final count = tiff.u16(ifdOffset);
  if (count > 512) throw const FormatException('ifd entry count too large');
  final entries = <int, _IfdEntry>{};
  for (var i = 0; i < count; i++) {
    final entryOffset = ifdOffset + 2 + i * 12;
    final tag = tiff.u16(entryOffset);
    final type = tiff.u16(entryOffset + 2);
    final valueCount = tiff.u32(entryOffset + 4);
    final size = _typeSize(type) * valueCount;
    // 总长 ≤4 字节时值内联在条目的 4 字节字段里，否则字段里存的是偏移
    final valueOffset = size <= 4 ? entryOffset + 8 : tiff.u32(entryOffset + 8);
    entries[tag] = _IfdEntry(tag, type, valueCount, valueOffset);
  }
  return entries;
}

/// 读 ASCII 标签（如 GPS 方向 "N"/"E"、日期字符串），去掉结尾的 \0 与空白。
String? _readAscii(_TiffReader tiff, _IfdEntry? entry) {
  if (entry == null || entry.type != 2 || entry.count == 0) return null;
  try {
    final raw = tiff.slice(entry.valueOffset, entry.count);
    final codes = <int>[];
    for (final b in raw) {
      if (b == 0) break;
      codes.add(b);
    }
    final s = String.fromCharCodes(codes).trim();
    return s.isEmpty ? null : s;
  } catch (_) {
    return null;
  }
}

/// 读 LONG/SHORT 指针标签（ExifIFD / GPSIFD 的偏移）。
int? _readPointer(_TiffReader tiff, _IfdEntry? entry) {
  if (entry == null || entry.count == 0) return null;
  try {
    if (entry.type == 4) return tiff.u32(entry.valueOffset);
    if (entry.type == 3) return tiff.u16(entry.valueOffset);
    return null;
  } catch (_) {
    return null;
  }
}

/// 读 GPS 坐标标签：3 个 RATIONAL（度/分/秒）转十进制；分母为 0、
/// 分秒越界或数值不合法都返回 null。
double? _readCoordinate(_TiffReader tiff, _IfdEntry? entry) {
  if (entry == null || entry.type != 5 || entry.count < 3) return null;
  try {
    final parts = <double>[];
    for (var i = 0; i < 3; i++) {
      final numerator = tiff.u32(entry.valueOffset + i * 8);
      final denominator = tiff.u32(entry.valueOffset + i * 8 + 4);
      if (denominator == 0) return null;
      parts.add(numerator / denominator);
    }
    final degrees = parts[0];
    final minutes = parts[1];
    final seconds = parts[2];
    if (!degrees.isFinite || degrees < 0 || degrees > 180) return null;
    if (minutes < 0 || minutes >= 60 || seconds < 0 || seconds >= 60) {
      return null;
    }
    return degrees + minutes / 60 + seconds / 3600;
  } catch (_) {
    return null;
  }
}

/// 解析 EXIF 日期字符串「YYYY:MM:DD HH:MM:SS」；全零或越界返回 null。
DateTime? _parseExifDate(String? raw) {
  if (raw == null) return null;
  final match = RegExp(r'^(\d{4}):(\d{2}):(\d{2})[ ](\d{2}):(\d{2}):(\d{2})')
      .firstMatch(raw);
  if (match == null) return null;
  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final day = int.parse(match.group(3)!);
  final hour = int.parse(match.group(4)!);
  final minute = int.parse(match.group(5)!);
  final second = int.parse(match.group(6)!);
  if (year < 1990 || year > 2100) return null;
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  if (hour > 23 || minute > 59 || second > 60) return null;
  final date = DateTime(year, month, day, hour, minute, second);
  // DateTime 会自动进位（如 2 月 30 日），回读不一致说明日期本身不合法
  if (date.year != year || date.month != month || date.day != day) {
    return null;
  }
  return date;
}

PhotoExif _parseTiff(Uint8List bytes, int tiffStart) {
  if (tiffStart + 8 > bytes.length) return const PhotoExif();
  final Endian endian;
  if (bytes[tiffStart] == 0x49 && bytes[tiffStart + 1] == 0x49) {
    endian = Endian.little; // II
  } else if (bytes[tiffStart] == 0x4D && bytes[tiffStart + 1] == 0x4D) {
    endian = Endian.big; // MM
  } else {
    return const PhotoExif();
  }
  final tiff = _TiffReader(bytes, tiffStart, endian);
  if (tiff.u16(2) != 42) return const PhotoExif();
  final ifd0Offset = tiff.u32(4);
  final ifd0 = _readIfd(tiff, ifd0Offset);

  DateTime? takenAt = _parseExifDate(_readAscii(tiff, ifd0[0x0132]));

  final exifOffset = _readPointer(tiff, ifd0[0x8769]);
  if (exifOffset != null) {
    try {
      final exifIfd = _readIfd(tiff, exifOffset);
      takenAt =
          _parseExifDate(_readAscii(tiff, exifIfd[0x9003])) ??
          _parseExifDate(_readAscii(tiff, exifIfd[0x9004])) ??
          takenAt;
    } catch (_) {
      // ExifIFD 损坏不影响 GPS 与 IFD0 日期
    }
  }

  double? lat;
  double? lng;
  final gpsOffset = _readPointer(tiff, ifd0[0x8825]);
  if (gpsOffset != null) {
    try {
      final gpsIfd = _readIfd(tiff, gpsOffset);
      final latRef = _readAscii(tiff, gpsIfd[0x0001])?.toUpperCase();
      final lngRef = _readAscii(tiff, gpsIfd[0x0003])?.toUpperCase();
      final rawLat = _readCoordinate(tiff, gpsIfd[0x0002]);
      final rawLng = _readCoordinate(tiff, gpsIfd[0x0004]);
      if (rawLat != null && rawLat <= 90) {
        lat = latRef == 'S' ? -rawLat : rawLat;
      }
      if (rawLng != null && rawLng <= 180) {
        lng = lngRef == 'W' ? -rawLng : rawLng;
      }
      // (0, 0) 是相机没定位时常见的占位值，不当作真实定位
      if (lat == 0 && lng == 0) {
        lat = null;
        lng = null;
      }
      // 经纬度缺一不可，单边坐标对足迹没有意义
      if (lat == null || lng == null) {
        lat = null;
        lng = null;
      }
    } catch (_) {
      lat = null;
      lng = null;
    }
  }

  return PhotoExif(lat: lat, lng: lng, takenAt: takenAt);
}
