// 相册回填纯逻辑测试：自构造带 GPS 的最小 JPEG 字节验证 EXIF 解析
// （II/MM 双字节序、南纬西经、无 EXIF、截断），以及就近城市与聚类规则。

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/album_backfill.dart';
import 'package:lifeos_app/utils/photo_exif.dart';

/// 构造一张带 EXIF 的最小 JPEG：
/// SOI + APP1(Exif) + EOI。TIFF 布局（偏移相对 TIFF 头）：
///   0   TIFF 头（8 字节）
///   8   IFD0：DateTime / ExifIFD 指针 / GPSIFD 指针（3 条，42 字节）
///   50  ExifIFD：DateTimeOriginal（1 条，18 字节）
///   68  GPSIFD：LatRef / Lat / LngRef / Lng（4 条，54 字节）
///   122 数据区：两个日期字符串（各 20）+ 两组坐标 RATIONAL（各 24）
Uint8List buildExifJpeg({
  required Endian endian,
  String latRef = 'N',
  String lngRef = 'E',
}) {
  const tiffLength = 210;
  final tiff = Uint8List(tiffLength);
  final data = ByteData.view(tiff.buffer);

  void u16(int offset, int value) => data.setUint16(offset, value, endian);
  void u32(int offset, int value) => data.setUint32(offset, value, endian);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      tiff[offset + i] = value.codeUnitAt(i);
    }
  }

  void entry(int offset, int tag, int type, int count, int valueOrOffset) {
    u16(offset, tag);
    u16(offset + 2, type);
    u32(offset + 4, count);
    u32(offset + 8, valueOrOffset);
  }

  // TIFF 头
  if (endian == Endian.little) {
    tiff[0] = 0x49; // I
    tiff[1] = 0x49;
  } else {
    tiff[0] = 0x4D; // M
    tiff[1] = 0x4D;
  }
  u16(2, 42);
  u32(4, 8); // IFD0 偏移

  // IFD0 @8
  u16(8, 3);
  entry(10, 0x0132, 2, 20, 122); // DateTime → 数据区 122
  entry(22, 0x8769, 4, 1, 50); // ExifIFD 指针
  entry(34, 0x8825, 4, 1, 68); // GPSIFD 指针
  u32(46, 0); // next IFD

  // ExifIFD @50
  u16(50, 1);
  entry(52, 0x9003, 2, 20, 142); // DateTimeOriginal → 数据区 142
  u32(64, 0);

  // GPSIFD @68
  u16(68, 4);
  // LatRef / LngRef 是 2 字节 ASCII，内联在值字段里
  u16(70, 0x0001);
  u16(72, 2);
  u32(74, 2);
  tiff[78] = latRef.codeUnitAt(0);
  tiff[79] = 0;
  entry(82, 0x0002, 5, 3, 162); // GPSLatitude → 数据区 162
  u16(94, 0x0003);
  u16(96, 2);
  u32(98, 2);
  tiff[102] = lngRef.codeUnitAt(0);
  tiff[103] = 0;
  entry(106, 0x0004, 5, 3, 186); // GPSLongitude → 数据区 186
  u32(118, 0);

  // 数据区
  ascii(122, '2024:05:01 10:00:00');
  ascii(142, '2024:05:02 12:30:45');
  // 成都约 30.657 / 104.065：
  // 纬度 30° 39′ 25.2″，经度 104° 3′ 54″
  final rationals = <List<int>>[
    [30, 1],
    [39, 1],
    [252, 10],
    [104, 1],
    [3, 1],
    [54, 1],
  ];
  for (var i = 0; i < rationals.length; i++) {
    u32(162 + i * 8, rationals[i][0]);
    u32(162 + i * 8 + 4, rationals[i][1]);
  }

  // JPEG：SOI + APP1(Exif\0\0 + TIFF) + EOI
  final app1Length = 2 + 6 + tiffLength;
  final jpeg = Uint8List(2 + 2 + app1Length + 2);
  jpeg[0] = 0xFF;
  jpeg[1] = 0xD8;
  jpeg[2] = 0xFF;
  jpeg[3] = 0xE1;
  jpeg[4] = (app1Length >> 8) & 0xFF;
  jpeg[5] = app1Length & 0xFF;
  jpeg.setRange(6, 10, 'Exif'.codeUnits);
  jpeg[10] = 0;
  jpeg[11] = 0;
  jpeg.setRange(12, 12 + tiffLength, tiff);
  jpeg[jpeg.length - 2] = 0xFF;
  jpeg[jpeg.length - 1] = 0xD9;
  return jpeg;
}

BackfillPhotoInput photo(
  String path, {
  double? lat,
  double? lng,
  DateTime? takenAt,
  String? manualCityName,
  String? manualProvince,
}) {
  return BackfillPhotoInput(
    path: path,
    exif: PhotoExif(lat: lat, lng: lng, takenAt: takenAt),
    manualCityName: manualCityName,
    manualProvince: manualProvince,
  );
}

void main() {
  group('parsePhotoExif', () {
    test('II 小端：成都坐标与 DateTimeOriginal', () {
      final exif = parsePhotoExif(buildExifJpeg(endian: Endian.little));
      expect(exif.hasGps, isTrue);
      expect(exif.lat, closeTo(30.657, 0.0001));
      expect(exif.lng, closeTo(104.065, 0.0001));
      // 优先 DateTimeOriginal(05-02) 而不是 IFD0 DateTime(05-01)
      expect(exif.takenAt, DateTime(2024, 5, 2, 12, 30, 45));
    });

    test('MM 大端：成都坐标与 DateTimeOriginal', () {
      final exif = parsePhotoExif(buildExifJpeg(endian: Endian.big));
      expect(exif.hasGps, isTrue);
      expect(exif.lat, closeTo(30.657, 0.0001));
      expect(exif.lng, closeTo(104.065, 0.0001));
      expect(exif.takenAt, DateTime(2024, 5, 2, 12, 30, 45));
    });

    test('南纬 / 西经取负', () {
      final exif = parsePhotoExif(
        buildExifJpeg(endian: Endian.little, latRef: 'S', lngRef: 'W'),
      );
      expect(exif.lat, closeTo(-30.657, 0.0001));
      expect(exif.lng, closeTo(-104.065, 0.0001));
    });

    test('无 EXIF 的 JPEG 返回空', () {
      // SOI + APP0(JFIF) + EOI
      final jpeg = Uint8List.fromList([
        0xFF,
        0xD8,
        0xFF,
        0xE0,
        0x00,
        0x10,
        ...'JFIF'.codeUnits,
        0x00,
        0x01,
        0x01,
        0x00,
        0x00,
        0x01,
        0x00,
        0x01,
        0x00,
        0x00,
        0xFF,
        0xD9,
      ]);
      final exif = parsePhotoExif(jpeg);
      expect(exif.hasGps, isFalse);
      expect(exif.takenAt, isNull);
    });

    test('截断字节返回空不抛异常', () {
      final full = buildExifJpeg(endian: Endian.little);
      for (final cut in [0, 2, 10, 30, 80]) {
        final exif = parsePhotoExif(Uint8List.sublistView(full, 0, cut));
        expect(exif.hasGps, isFalse, reason: 'cut=$cut');
        expect(exif.takenAt, isNull, reason: 'cut=$cut');
      }
    });

    test('非 JPEG（PNG 头）返回空', () {
      final png = Uint8List.fromList([
        0x89,
        0x50,
        0x4E,
        0x47,
        0x0D,
        0x0A,
        0x1A,
        0x0A,
        0x00,
        0x00,
        0x00,
        0x0D,
      ]);
      final exif = parsePhotoExif(png);
      expect(exif.hasGps, isFalse);
      expect(exif.takenAt, isNull);
    });
  });

  group('nearestCityForBackfill / isLikelyOverseas', () {
    test('成都坐标就近匹配成都', () {
      final nearest = nearestCityForBackfill(30.657, 104.065);
      expect(nearest, isNotNull);
      expect(nearest!.city.name, '成都');
      expect(nearest.province, '四川');
      expect(nearest.distanceKm, lessThan(20));
      expect(isLikelyOverseas(30.657, 104.065, nearest), isFalse);
    });

    test('东京坐标判境外', () {
      final nearest = nearestCityForBackfill(35.681, 139.767);
      expect(isLikelyOverseas(35.681, 139.767, nearest), isTrue);
    });

    test('非法坐标返回 null', () {
      expect(nearestCityForBackfill(999, 104), isNull);
      expect(nearestCityForBackfill(double.nan, 104), isNull);
    });
  });

  group('clusterBackfillDrafts', () {
    test('同城间隔 >3 天拆成不同行程', () {
      final drafts = clusterBackfillDrafts([
        photo(
          'a.jpg',
          lat: 30.657,
          lng: 104.065,
          takenAt: DateTime(2024, 5, 1),
        ),
        photo('b.jpg', lat: 30.66, lng: 104.06, takenAt: DateTime(2024, 5, 2)),
        photo('c.jpg', lat: 30.65, lng: 104.07, takenAt: DateTime(2024, 5, 10)),
      ]);
      expect(drafts.length, 2);
      expect(drafts[0].cityName, '成都');
      expect(drafts[0].province, '四川');
      expect(drafts[0].photos.length, 2);
      expect(drafts[0].startDate, DateTime(2024, 5, 1));
      expect(drafts[0].endDate, DateTime(2024, 5, 2));
      expect(drafts[1].photos.length, 1);
      expect(drafts[1].startDate, DateTime(2024, 5, 10));
      expect(drafts.every((d) => !d.overseas), isTrue);
    });

    test('无定位且未手动选城市不进草稿；手动选城市后并入', () {
      final unrecognized = photo('x.jpg', takenAt: DateTime(2024, 5, 1));
      expect(clusterBackfillDrafts([unrecognized]), isEmpty);

      final drafts = clusterBackfillDrafts([
        photo(
          'x.jpg',
          takenAt: DateTime(2024, 5, 1),
          manualCityName: '成都',
          manualProvince: '四川',
        ),
      ]);
      expect(drafts.length, 1);
      expect(drafts.single.cityName, '成都');
      expect(drafts.single.province, '四川');
      // 无 GPS 时草稿坐标退回城市表坐标
      expect(drafts.single.lat, closeTo(30.5728, 0.001));
      expect(drafts.single.lng, closeTo(104.0668, 0.001));
    });

    test('境外照片单独成草稿并标注', () {
      final drafts = clusterBackfillDrafts([
        photo(
          't.jpg',
          lat: 35.681,
          lng: 139.767,
          takenAt: DateTime(2024, 4, 1),
        ),
        photo(
          'c.jpg',
          lat: 30.657,
          lng: 104.065,
          takenAt: DateTime(2024, 5, 1),
        ),
      ]);
      expect(drafts.length, 2);
      final overseas = drafts.firstWhere((d) => d.overseas);
      expect(overseas.cityName, startsWith('境外（'));
      expect(overseas.province, isEmpty);
      expect(overseas.lat, closeTo(35.681, 0.001));
    });

    test('无日期照片归入同城段；全无日期以今天兜底并标注', () {
      final mixed = clusterBackfillDrafts([
        photo(
          'a.jpg',
          lat: 30.657,
          lng: 104.065,
          takenAt: DateTime(2024, 5, 1),
        ),
        photo('b.jpg', lat: 30.66, lng: 104.06),
      ]);
      expect(mixed.length, 1);
      expect(mixed.single.photos.length, 2);
      expect(mixed.single.dateUnknown, isFalse);
      expect(mixed.single.startDate, DateTime(2024, 5, 1));

      final undatedOnly = clusterBackfillDrafts([
        photo('b.jpg', lat: 30.66, lng: 104.06),
      ], now: DateTime(2026, 1, 2, 15, 30));
      expect(undatedOnly.length, 1);
      expect(undatedOnly.single.dateUnknown, isTrue);
      expect(undatedOnly.single.startDate, DateTime(2026, 1, 2));
      expect(undatedOnly.single.endDate, DateTime(2026, 1, 2));
    });
  });
}
