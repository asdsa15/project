// LifeOS v1.8.1 快递单号 / 取件短信智能识别（纯 Dart，不依赖 Flutter，便于单测）。
//
// - detectCarrierByTrackingNo：常见快递单号前缀/号段规则秒识快递公司；
// - looksLikeTrackingNo：判断一段文本是否像一个快递单号；
// - detectCarrierFromText：从短信/文案关键词识别快递公司；
// - parsePickupSms：从菜鸟驿站/丰巢/驿站取件短信中抽取单号、快递公司、取件码与驿站位置。
library;

/// 快递公司下拉选项（与个人扩展中心快递弹窗一致）。
const List<String> kPackageCarriers = <String>[
  '顺丰',
  '中通',
  '圆通',
  '申通',
  '韵达',
  '极兔',
  '京东',
  '邮政 EMS',
  '德邦',
  '菜鸟',
  '其他',
];

/// 按单号前缀/号段规则识别快递公司；无法判断返回 null。
/// 规则（忽略大小写与空白）：
///  - SF → 顺丰；JD / JDX / JDVA → 京东；YT → 圆通；JT → 极兔；ST / 77 → 申通；
///  - 75 / 78 / 73 → 中通；43 / 46 → 韵达；10 / 11 / 12 / 98 → 邮政 EMS。
String? detectCarrierByTrackingNo(String no) {
  final s = no.trim().toUpperCase().replaceAll(RegExp(r'\s+'), '');
  if (s.isEmpty) return null;
  if (s.startsWith('SF')) return '顺丰';
  if (s.startsWith('JD')) return '京东';
  if (s.startsWith('YT')) return '圆通';
  if (s.startsWith('JT')) return '极兔';
  if (s.startsWith('ST')) return '申通';
  if (s.startsWith('75') || s.startsWith('78') || s.startsWith('73')) {
    return '中通';
  }
  if (s.startsWith('77')) return '申通';
  if (s.startsWith('43') || s.startsWith('46')) return '韵达';
  if (s.startsWith('10') ||
      s.startsWith('11') ||
      s.startsWith('12') ||
      s.startsWith('98')) {
    return '邮政 EMS';
  }
  return null;
}

/// 是否看起来像快递单号：6-30 位字母数字（忽略空白），且至少 6 位数字或命中已知前缀。
bool looksLikeTrackingNo(String text) {
  final s = text.trim().replaceAll(RegExp(r'\s+'), '');
  if (!RegExp(r'^[A-Za-z0-9]{6,30}$').hasMatch(s)) return false;
  if (detectCarrierByTrackingNo(s) != null) return true;
  final digits = RegExp(r'[0-9]').allMatches(s).length;
  return digits >= 6;
}

/// 从短信/分享文案关键词识别快递公司；无法判断返回 null。
String? detectCarrierFromText(String text) {
  final t = text.trim();
  if (t.isEmpty) return null;
  if (t.contains('顺丰')) return '顺丰';
  if (t.contains('京东')) return '京东';
  if (t.contains('极兔')) return '极兔';
  if (t.contains('申通')) return '申通';
  if (t.contains('圆通')) return '圆通';
  if (t.contains('中通')) return '中通';
  if (t.contains('韵达')) return '韵达';
  if (RegExp(r'EMS', caseSensitive: false).hasMatch(t) ||
      t.contains('邮政') ||
      t.contains('中国邮政')) {
    return '邮政 EMS';
  }
  if (t.contains('德邦')) return '德邦';
  if (t.contains('菜鸟')) return '菜鸟';
  return null;
}

/// 取件短信解析结果。
class PickupSmsInfo {
  const PickupSmsInfo({
    this.trackingNo,
    this.carrier,
    this.pickupCode,
    this.pickupStation,
  });

  final String? trackingNo;
  final String? carrier;
  final String? pickupCode;
  final String? pickupStation;

  bool get hasAny =>
      trackingNo != null ||
      carrier != null ||
      pickupCode != null ||
      pickupStation != null;

  bool get hasPickup =>
      (pickupCode ?? '').isNotEmpty || (pickupStation ?? '').isNotEmpty;

  @override
  String toString() =>
      'PickupSmsInfo(trackingNo: $trackingNo, carrier: $carrier, pickupCode: $pickupCode, pickupStation: $pickupStation)';
}

/// 解析菜鸟驿站/丰巢/快递柜取件短信（纯本地规则，离线可用，永不抛异常）。
PickupSmsInfo parsePickupSms(String text) {
  final t = text.trim();
  if (t.isEmpty) return const PickupSmsInfo();
  final trackingNo = _extractTrackingNo(t);
  return PickupSmsInfo(
    trackingNo: trackingNo,
    carrier: detectCarrierFromText(t) ??
        (trackingNo == null ? null : detectCarrierByTrackingNo(trackingNo)),
    pickupCode: _extractPickupCode(t),
    pickupStation: _extractPickupStation(t),
  );
}

String? _extractTrackingNo(String text) {
  final re = RegExp(r'\b([A-Za-z]{2,4}\d{8,18}|\d{10,20})\b');
  String? fallback;
  for (final m in re.allMatches(text)) {
    final raw = m.group(1)!;
    // 11 位手机号不当作单号
    if (RegExp(r'^1[3-9]\d{9}$').hasMatch(raw)) continue;
    if (detectCarrierByTrackingNo(raw) != null) return raw;
    fallback ??= raw;
  }
  if (fallback != null && looksLikeTrackingNo(fallback)) return fallback;
  return null;
}

String? _extractPickupCode(String text) {
  final labeled = RegExp(
    r'(?:取件码|取货码|取件号|凭码)\s*[:：]?\s*([A-Za-z0-9][A-Za-z0-9\-]{2,11})',
  ).firstMatch(text);
  if (labeled != null) return labeled.group(1);
  final dashed = RegExp(r'\b(\d{1,2}-\d{1,2}-\d{3,4})\b').firstMatch(text);
  if (dashed != null) return dashed.group(1);
  if (RegExp(r'取件码|丰巢|快递柜|驿站').hasMatch(text)) {
    final bare = RegExp(r'\b(\d{6,8})\b').firstMatch(text);
    if (bare != null) return bare.group(1);
  }
  return null;
}

String? _extractPickupStation(String text) {
  final loc = RegExp(
    r'(?:请到|请至|到|前往|位于|存放在|存入|放入|已到)\s*([^，。,！!；;：:\n]{2,20}?(?:驿站|丰巢|快递柜|代收点|服务站|自提柜))',
  ).firstMatch(text);
  if (loc != null) {
    final s = loc.group(1)!.trim().replaceAll(RegExp(r'^[：:，,、\s]+'), '');
    if (s.length >= 2) return s;
  }
  final kw = RegExp(r'驿站|丰巢|快递柜|菜鸟|速递易|近邻宝|兔喜|代收点|服务站');
  for (final m in RegExp(r'【([^】]{1,30})】').allMatches(text)) {
    final inner = m.group(1)!.trim();
    if (inner.isNotEmpty && kw.hasMatch(inner)) return inner;
  }
  final tail = RegExp(
    r'([A-Za-z0-9\u4e00-\u9fa5]{2,12}(?:驿站|丰巢|快递柜))',
  ).firstMatch(text);
  if (tail != null) return tail.group(1);
  return null;
}
