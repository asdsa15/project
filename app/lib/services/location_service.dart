import 'dart:io';

import 'package:flutter/services.dart';

/// 一次真实定位的结果：坐标 + 反向地理编码得到的地名。
class GeoFix {
  const GeoFix({
    required this.latitude,
    required this.longitude,
    this.label = '当前位置',
    this.accuracy,
  });

  final double latitude;
  final double longitude;

  /// 市/区县地名（如「简阳市」「成都市」）；反向地理编码失败时为「当前位置」。
  final String label;

  /// 定位精度（米）；系统未提供时为 null。
  final double? accuracy;

  /// 解析原生 `requestLocation` 返回的 map：`{lat: double, lng: double, label: String, accuracy: float?}`。
  /// 坐标缺失/非数字/越界时抛 [LocationException]。
  factory GeoFix.fromMap(Map<dynamic, dynamic> raw) {
    final double? lat = _asDouble(raw['lat'] ?? raw['latitude']);
    final double? lng = _asDouble(raw['lng'] ?? raw['longitude'] ?? raw['lon']);
    if (lat == null ||
        lng == null ||
        !lat.isFinite ||
        !lng.isFinite ||
        lat.abs() > 90 ||
        lng.abs() > 180) {
      throw const LocationException(
        code: 'unavailable',
        message: '定位返回的坐标无效，请重试',
      );
    }
    final rawLabel = raw['label']?.toString().trim() ?? '';
    final acc = _asDouble(raw['accuracy']);
    return GeoFix(
      latitude: lat,
      longitude: lng,
      label: rawLabel.isEmpty ? '当前位置' : rawLabel,
      accuracy: (acc != null && acc.isFinite && acc >= 0) ? acc : null,
    );
  }

  static double? _asDouble(dynamic v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v.trim());
    return null;
  }

  @override
  String toString() =>
      'GeoFix($latitude, $longitude, $label${accuracy == null ? '' : ', ±${accuracy!.toStringAsFixed(0)}m'})';
}

/// 定位失败：[code] 是稳定错误码（permission_denied / location_disabled / unavailable /
/// busy / cancelled / unsupported），[message] 是原生给的原始说明。
class LocationException implements Exception {
  const LocationException({required this.code, this.message = ''});

  final String code;
  final String message;

  /// 面向用户的中文提示（集中映射，原生只回错误码与简短说明）。
  String get userMessage {
    switch (code) {
      case 'permission_denied':
        return '没有定位权限，请去系统设置开启定位权限（设置 → 应用 → LifeOS → 权限 → 位置）';
      case 'location_disabled':
        return '系统定位已关闭，请在设置中开启定位服务后重试';
      case 'unavailable':
        return '当前位置暂时拿不到，请到开阔处或开启系统定位后重试';
      case 'busy':
        return '正在定位，请稍候再试';
      case 'cancelled':
        return '定位已取消，请重试';
      case 'unsupported':
        return '当前设备不支持实时定位，请手动选择地区';
      default:
        final trimmed = message.trim();
        return trimmed.isNotEmpty ? trimmed : '定位失败，请稍后重试';
    }
  }

  @override
  String toString() => 'LocationException($code): ${message.isEmpty ? userMessage : message}';
}

/// 定位能力入口：通过 MethodChannel `com.lifeos.lifeos_app/location` 调 Android 原生
/// 申请权限并取一次坐标；坐标只用于向 Open-Meteo 查实时天气，不上传服务器。
class LocationService {
  const LocationService();

  static const MethodChannel _ch =
      MethodChannel('com.lifeos.lifeos_app/location');

  /// 申请权限（如尚未授予）并定位。失败抛 [LocationException]；非 Android 抛 unsupported。
  Future<GeoFix> requestLocation() async {
    if (!Platform.isAndroid) {
      throw const LocationException(
        code: 'unsupported',
        message: '当前设备不支持实时定位，请手动选择地区',
      );
    }
    try {
      final raw = await _ch.invokeMapMethod<String, dynamic>('requestLocation');
      if (raw == null) {
        throw const LocationException(
          code: 'unavailable',
          message: '当前位置暂时拿不到，请到开阔处或开启系统定位后重试',
        );
      }
      return GeoFix.fromMap(raw);
    } on PlatformException catch (e) {
      final code = e.code.trim().isEmpty ? 'unavailable' : e.code.trim();
      throw LocationException(
        code: code,
        message: (e.message ?? '').trim().isEmpty
            ? '定位失败，请稍后重试'
            : e.message!.trim(),
      );
    } on MissingPluginException {
      throw const LocationException(
        code: 'unsupported',
        message: '当前设备不支持实时定位，请手动选择地区',
      );
    }
  }
}
