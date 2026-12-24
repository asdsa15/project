// 相册回填的纯逻辑：照片 GPS → 就近城市、境外判定、按城市与日期聚类成行程草稿。
//
// 不依赖 Flutter，可独立单测。城市表来自 china_cities.dart（离线内置），
// 距离用 footprint.dart 的 haversineKm。
// china_cities.dart 的 nearestChinaCity 带 45km 上限且不返回距离，
// 回填需要距离做境外判定，故这里另定义 nearestCityForBackfill。

import 'china_cities.dart';
import 'footprint.dart' show haversineKm;
import 'photo_exif.dart';

/// 就近匹配到的城市（含距离）。
class NearestCity {
  final String province;
  final CityInfo city;
  final double distanceKm;

  const NearestCity({
    required this.province,
    required this.city,
    required this.distanceKm,
  });
}

/// 在内置城市表中找离坐标最近的城市。坐标非法（非有限值/越界）返回 null。
NearestCity? nearestCityForBackfill(double lat, double lng) {
  if (!lat.isFinite || !lng.isFinite) return null;
  if (lat < -90 || lat > 90 || lng < -180 || lng > 180) return null;
  NearestCity? best;
  for (final item in allChinaCities) {
    final distance = haversineKm(lat, lng, item.city.lat, item.city.lng);
    if (best == null || distance < best.distanceKm) {
      best = NearestCity(
        province: item.province,
        city: item.city,
        distanceKm: distance,
      );
    }
  }
  return best;
}

/// 是否大概率在境外：坐标落在中国大致范围（纬度 3..54、经度 73..136）
/// 之外，或离最近的内置城市超过 300 公里（边境/海岛稀疏区宁可如实标
/// 境外让用户确认，也不硬套一个远城市）。
bool isLikelyOverseas(double lat, double lng, NearestCity? nearest) {
  if (lat < 3 || lat > 54 || lng < 73 || lng > 136) return true;
  if (nearest == null) return true;
  return nearest.distanceKm > 300;
}

/// 一张待回填照片：文件路径 + 已解析的 EXIF + 可选的手动选城市。
class BackfillPhotoInput {
  final String path;
  final PhotoExif exif;

  /// 用户手动指定的城市（无定位照片在 UI 里选）；有值时聚类以它为准，
  /// 覆盖 GPS 就近匹配（用户纠正优先）。
  String? manualCityName;
  String? manualProvince;

  BackfillPhotoInput({
    required this.path,
    this.exif = const PhotoExif(),
    this.manualCityName,
    this.manualProvince,
  });

  bool get hasManualCity =>
      manualCityName != null && manualCityName!.trim().isNotEmpty;
}

/// 聚类出的一条行程草稿（确认后对应一条 trips 记录）。
class BackfillDraft {
  final String cityName;
  final String province;

  /// 日期段（只有年月日，时分秒为 0）。
  final DateTime startDate;
  final DateTime endDate;
  final List<BackfillPhotoInput> photos;

  /// 草稿坐标：段内 GPS 照片的平均值；手动城市无 GPS 时用城市表坐标；
  /// 都没有时为 null。
  final double? lat;
  final double? lng;

  /// 境外定位草稿（城市名是「境外（纬度, 经度）」式可读名）。
  final bool overseas;

  /// 段内照片都没有拍摄日期、日期暂按今天兜底时为 true（UI 需标注）。
  final bool dateUnknown;

  const BackfillDraft({
    required this.cityName,
    required this.province,
    required this.startDate,
    required this.endDate,
    required this.photos,
    this.lat,
    this.lng,
    this.overseas = false,
    this.dateUnknown = false,
  });
}

/// 同城相邻照片间隔超过这个天数，就拆成两段行程。
const int kBackfillSplitGapDays = 3;

class _Group {
  _Group({
    required this.cityName,
    required this.province,
    required this.overseas,
    this.fallbackLat,
    this.fallbackLng,
  });

  final String cityName;
  final String province;
  final bool overseas;
  final double? fallbackLat;
  final double? fallbackLng;
  final List<BackfillPhotoInput> photos = [];
}

DateTime _dayOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// 把照片聚类成行程草稿：
///
/// - 手动选了城市的按手动城市聚类；有 GPS 的按就近城市聚类；
///   境外照片按约 0.1° 网格单独聚类并标 [BackfillDraft.overseas]；
/// - 无 GPS 且未手动选城市的不进草稿（UI 单独列出让用户选城市）；
/// - 同组内按拍摄日期排序，相邻间隔 > [kBackfillSplitGapDays] 天拆段；
/// - 无日期照片归入同组最近（最后）一段；同组全无日期时以今天为日期
///   单独成段并标 [BackfillDraft.dateUnknown]。
///
/// [now] 仅为可测性注入，默认取当前时间。结果按开始日期、城市名排序。
List<BackfillDraft> clusterBackfillDrafts(
  List<BackfillPhotoInput> photos, {
  DateTime? now,
}) {
  final today = _dayOnly(now ?? DateTime.now());
  final groups = <String, _Group>{};

  for (final photo in photos) {
    if (photo.hasManualCity) {
      final cityName = photo.manualCityName!.trim();
      final manualProvince = photo.manualProvince?.trim() ?? '';
      final located = findChinaCity(
        cityName,
        preferProvince: manualProvince.isEmpty ? null : manualProvince,
      );
      final province = manualProvince.isNotEmpty
          ? manualProvince
          : (located?.province ?? '');
      final key = 'manual|$province|$cityName';
      final group = groups.putIfAbsent(
        key,
        () => _Group(
          cityName: cityName,
          province: province,
          overseas: false,
          fallbackLat: located?.city.lat,
          fallbackLng: located?.city.lng,
        ),
      );
      group.photos.add(photo);
      continue;
    }

    if (!photo.exif.hasGps) continue; // 无定位且未手动选城市：不进草稿
    final lat = photo.exif.lat!;
    final lng = photo.exif.lng!;
    final nearest = nearestCityForBackfill(lat, lng);
    if (isLikelyOverseas(lat, lng, nearest)) {
      // 境外按 0.1° 网格聚类：同一地点的一组照片合成一段，
      // 相距远的境外地点自然分开；城市名在成段时用平均坐标生成。
      final key = 'overseas|${(lat * 10).round()}|${(lng * 10).round()}';
      final group = groups.putIfAbsent(
        key,
        () => _Group(cityName: '', province: '', overseas: true),
      );
      group.photos.add(photo);
    } else {
      final key = 'city|${nearest!.province}|${nearest.city.name}';
      final group = groups.putIfAbsent(
        key,
        () => _Group(
          cityName: nearest.city.name,
          province: nearest.province,
          overseas: false,
          fallbackLat: nearest.city.lat,
          fallbackLng: nearest.city.lng,
        ),
      );
      group.photos.add(photo);
    }
  }

  final drafts = <BackfillDraft>[];
  for (final group in groups.values) {
    drafts.addAll(_draftsForGroup(group, today));
  }
  drafts.sort((a, b) {
    final byDate = a.startDate.compareTo(b.startDate);
    if (byDate != 0) return byDate;
    return a.cityName.compareTo(b.cityName);
  });
  return drafts;
}

List<BackfillDraft> _draftsForGroup(_Group group, DateTime today) {
  final dated = group.photos.where((p) => p.exif.takenAt != null).toList()
    ..sort((a, b) => a.exif.takenAt!.compareTo(b.exif.takenAt!));
  final undated = group.photos.where((p) => p.exif.takenAt == null).toList();

  // 按日期间隔拆段
  final segments = <List<BackfillPhotoInput>>[];
  for (final photo in dated) {
    if (segments.isEmpty) {
      segments.add([photo]);
      continue;
    }
    final lastDay = _dayOnly(segments.last.last.exif.takenAt!);
    final day = _dayOnly(photo.exif.takenAt!);
    if (day.difference(lastDay).inDays > kBackfillSplitGapDays) {
      segments.add([photo]);
    } else {
      segments.last.add(photo);
    }
  }

  if (segments.isEmpty) {
    // 全组无日期：以今天兜底单独成段，UI 标注日期未知
    return [
      _buildDraft(
        group,
        undated,
        startDate: today,
        endDate: today,
        dateUnknown: true,
      ),
    ];
  }

  // 无日期照片归入同组最近（最后）一段
  if (undated.isNotEmpty) segments.last.addAll(undated);

  return [
    for (final segment in segments)
      _buildDraft(
        group,
        segment,
        startDate: _dayOnly(
          segment
              .where((p) => p.exif.takenAt != null)
              .map((p) => p.exif.takenAt!)
              .reduce((a, b) => a.isBefore(b) ? a : b),
        ),
        endDate: _dayOnly(
          segment
              .where((p) => p.exif.takenAt != null)
              .map((p) => p.exif.takenAt!)
              .reduce((a, b) => a.isAfter(b) ? a : b),
        ),
        dateUnknown: false,
      ),
  ];
}

BackfillDraft _buildDraft(
  _Group group,
  List<BackfillPhotoInput> segment, {
  required DateTime startDate,
  required DateTime endDate,
  required bool dateUnknown,
}) {
  // 段坐标：GPS 照片平均值优先，否则退回城市表坐标
  double? lat;
  double? lng;
  final gpsPhotos = segment.where((p) => p.exif.hasGps).toList();
  if (gpsPhotos.isNotEmpty) {
    lat =
        gpsPhotos.map((p) => p.exif.lat!).reduce((a, b) => a + b) /
        gpsPhotos.length;
    lng =
        gpsPhotos.map((p) => p.exif.lng!).reduce((a, b) => a + b) /
        gpsPhotos.length;
  } else {
    lat = group.fallbackLat;
    lng = group.fallbackLng;
  }

  var cityName = group.cityName;
  if (group.overseas) {
    cityName = '境外（${lat!.toStringAsFixed(3)}, ${lng!.toStringAsFixed(3)}）';
  }

  return BackfillDraft(
    cityName: cityName,
    province: group.province,
    startDate: startDate,
    endDate: endDate,
    photos: List.unmodifiable(segment),
    lat: lat,
    lng: lng,
    overseas: group.overseas,
    dateUnknown: dateUnknown,
  );
}
