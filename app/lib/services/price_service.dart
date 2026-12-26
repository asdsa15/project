// LifeOS v1.6 价格追踪客户端（心愿条目 / 历史价 / 目标价提醒 / 条码查本地价史）。
//
// 设计：
//  - 纯 helper（parsePositivePriceValue / parsePriceHistoryList / computePriceStats /
//    targetStatusText / formatPriceAmount ...）不依赖网络，可在单测离线验证；
//  - 服务端是价格数据的唯一事实来源（逐条记录、历史最低、目标价提醒幂等都在服务端完成），
//    客户端只做展示与调用；统计纯函数用于乐观预览/离线兜底，规则与服务端一致；
//  - 只依赖 http + shared_preferences（均已在 pubspec），不引入新包；
//  - 服务器地址与访问密钥复用设置页写入的 SharedPreferences（server_url / api_key），
//    每次请求现读，避免在模块里缓存密钥；错误信息不回显密钥或请求头。

import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_boundary_guard.dart';
import 'vision_preprocess_service.dart';

/// 价格来源枚举（与 server/src/lib/price-tracker.ts PRICE_SOURCES 对齐）。
const List<String> kPriceSources = ['manual', 'screenshot', 'scan', 'import'];

String priceSourceLabel(dynamic source) {
  switch (source?.toString().trim()) {
    case 'screenshot':
      return '截图识价';
    case 'scan':
      return '扫码';
    case 'import':
      return '导入';
    case 'manual':
    default:
      return '手动录入';
  }
}

/// 把任意来源值规范为四值枚举之一；未知值回退 manual（与服务端 normalizePriceSource 一致）。
String normalizePriceSourceValue(dynamic raw) {
  final s = raw?.toString().trim().toLowerCase() ?? '';
  switch (s) {
    case 'manual':
    case 'screenshot':
    case 'scan':
    case 'import':
      return s;
    case 'image':
    case 'ocr':
    case 'screenshot_ocr':
    case 'photo':
      return 'screenshot';
    case 'scan_code':
    case 'barcode':
      return 'scan';
    default:
      return 'manual';
  }
}

/// 解析正数价格：只接受有限正数（容忍 `¥`/`￥`/千分位/`元`），四舍五入到分；非法返回 null。
double? parsePositivePriceValue(dynamic raw) {
  double? v;
  if (raw is num) {
    v = raw.toDouble();
  } else if (raw is String) {
    var s = raw.trim();
    s = s.replaceAll(RegExp(r'[¥￥,，\s]'), '').replaceAll(RegExp(r'元.*$'), '');
    if (s.isEmpty) return null;
    v = double.tryParse(s);
  } else {
    return null;
  }
  if (v == null || v.isNaN || v.isInfinite || v <= 0) return null;
  if (v > 1e9) return null;
  return (v * 100).round() / 100;
}

/// 金额展示：`¥12.50`；非法/缺失显示 `—`。
String formatPriceAmount(dynamic raw) {
  final v = parsePositivePriceValue(raw);
  if (v == null) return '—';
  return '¥${v.toStringAsFixed(2)}';
}

/// 价格记录时间 → 本地可读文本：同年 `MM-DD HH:mm`，跨年 `YYYY-MM-DD HH:mm`；解析失败原样返回。
String formatPriceTime(dynamic iso, {DateTime? now}) {
  if (iso == null) return '';
  final s = iso.toString().trim();
  if (s.isEmpty) return '';
  final dt = DateTime.tryParse(s)?.toLocal();
  if (dt == null) return s;
  final ref = (now ?? DateTime.now()).toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  final hm = '${two(dt.hour)}:${two(dt.minute)}';
  if (dt.year == ref.year) return '${two(dt.month)}-${two(dt.day)} $hm';
  return '${dt.year}-${two(dt.month)}-${two(dt.day)} $hm';
}

/// 单条价格记录（规范化后）。
class PricePoint {
  const PricePoint({
    required this.at,
    required this.price,
    this.source = 'manual',
    this.note,
  });

  final String at;
  final double price;
  final String source;
  final String? note;

  DateTime? get atTime => DateTime.tryParse(at);

  Map<String, dynamic> toJson() => {
    'at': at,
    'price': price,
    'source': normalizePriceSourceValue(source),
    if (note != null && note!.trim().isNotEmpty) 'note': note,
  };
}

PricePoint? _pointFromEntry(dynamic raw) {
  if (raw == null) return null;
  if (raw is num || raw is String) {
    final p = parsePositivePriceValue(raw);
    if (p == null) return null;
    // 裸数字旧条目没有时间信息：放到最早（1970），避免冒充「最新价」。
    return PricePoint(at: DateTime.utc(1970).toIso8601String(), price: p);
  }
  if (raw is! Map) return null;
  final m = raw;
  final price = parsePositivePriceValue(
    m['price'] ?? m['current_price'] ?? m['amount'] ?? m['p'] ?? m['value'],
  );
  if (price == null) return null;
  var atRaw =
      m['at'] ??
      m['date'] ??
      m['time'] ??
      m['recorded_at'] ??
      m['updated_at'] ??
      m['ts'];
  String at;
  final parsed = atRaw == null ? null : DateTime.tryParse(atRaw.toString());
  if (parsed != null) {
    at = parsed.toUtc().toIso8601String();
  } else {
    // 没有时间信息的旧条目：放到最早，避免冒充「最新价」；与服务端一样无法判断时排序靠前
    at = DateTime.utc(1970).toIso8601String();
  }
  final source = normalizePriceSourceValue(m['source']);
  final noteRaw = m['note'] ?? m['memo'];
  final note = noteRaw is String && noteRaw.trim().isNotEmpty
      ? noteRaw.trim()
      : null;
  return PricePoint(at: at, price: price, source: source, note: note);
}

/// 容错解析价史：支持规范数组、JSON 字符串、旧格式对象 (date/time, amount/p)、数字数组、
/// 包裹对象 ({history:[...]} / {price_history_json:"..."})、手写 `价格@时间; ...`；非法项丢弃，
/// 输出按时间升序。与服务端 parsePriceHistory 的兼容口径保持一致。
List<PricePoint> parsePriceHistoryList(dynamic raw, {int depth = 0}) {
  if (raw == null || depth > 4) return const [];
  if (raw is String) {
    final s = raw.trim();
    if (s.isEmpty) return const [];
    dynamic decoded;
    try {
      decoded = jsonDecode(s);
    } catch (_) {
      return _parseLoosePriceText(s);
    }
    return parsePriceHistoryList(decoded, depth: depth + 1);
  }
  if (raw is Map) {
    for (final k in const [
      'history',
      'price_history',
      'price_history_json',
      'items',
      'records',
      'prices',
    ]) {
      if (raw.containsKey(k)) {
        final inner = parsePriceHistoryList(raw[k], depth: depth + 1);
        if (inner.isNotEmpty) return inner;
      }
    }
    final one = _pointFromEntry(raw);
    return one == null ? const [] : [one];
  }
  if (raw is List) {
    final points = <PricePoint>[];
    for (final e in raw) {
      final p = _pointFromEntry(e);
      if (p != null) points.add(p);
    }
    points.sort((a, b) {
      final ta = a.atTime?.millisecondsSinceEpoch ?? 0;
      final tb = b.atTime?.millisecondsSinceEpoch ?? 0;
      return ta.compareTo(tb);
    });
    return points;
  }
  return const [];
}

List<PricePoint> _parseLoosePriceText(String s) {
  final out = <PricePoint>[];
  for (final part in s.split(RegExp(r'[;；\n]+'))) {
    final seg = part.trim();
    if (seg.isEmpty) continue;
    final m = RegExp(r'^([¥￥]?\s*\d+(?:\.\d+)?)\s*(?:@\s*(\S+))?')
        .firstMatch(seg);
    if (m == null) continue;
    final price = parsePositivePriceValue(m.group(1));
    if (price == null) continue;
    final at = m.group(2) == null
        ? DateTime.now().toUtc().toIso8601String()
        : (DateTime.tryParse(m.group(2)!)?.toUtc().toIso8601String() ??
              DateTime.now().toUtc().toIso8601String());
    out.add(PricePoint(at: at, price: price));
  }
  return out;
}

/// 目标价状态摘要（与服务端 computePriceStats 同口径）。
class PriceStats {
  const PriceStats({
    required this.history,
    this.current,
    this.currentAt,
    this.lowest,
    this.lowestAt,
    this.targetPrice,
    this.gapToTarget,
    this.latestSource,
  });

  final List<PricePoint> history;
  final double? current;
  final String? currentAt;
  final double? lowest;
  final String? lowestAt;
  final double? targetPrice;

  /// 当前价 − 目标价（正数=还差这么多；<=0 表示已低于/等于目标价）。
  final double? gapToTarget;
  final String? latestSource;

  int get count => history.length;
  bool get hasHistory => history.isNotEmpty;
  bool get atTarget =>
      current != null && targetPrice != null && current! <= targetPrice!;
  bool get hasTarget => targetPrice != null;

  String get latestSourceLabel => priceSourceLabel(latestSource);
}

/// 计算当前价（时间最新一条）、历史最低、目标价状态。
PriceStats computePriceStats(dynamic rawHistory, dynamic rawTarget) {
  final history = parsePriceHistoryList(rawHistory);
  final target = parsePositivePriceValue(rawTarget);
  if (history.isEmpty) {
    return PriceStats(history: const [], targetPrice: target);
  }
  final current = history.last;
  var lowest = history.first;
  for (final p in history) {
    if (p.price < lowest.price) lowest = p;
  }
  final gap = target == null
      ? null
      : ((current.price - target) * 100).round() / 100;
  return PriceStats(
    history: history,
    current: current.price,
    currentAt: current.at,
    lowest: lowest.price,
    lowestAt: lowest.at,
    targetPrice: target,
    gapToTarget: gap,
    latestSource: current.source,
  );
}

/// 目标价状态文案：已达标 / 距目标还差 / 未设目标价。
String targetStatusText(PriceStats s) {
  if (s.targetPrice == null) return '未设目标价';
  if (s.current == null) return '还没有价格记录';
  if (s.atTarget) {
    final diff = ((s.targetPrice! - s.current!) * 100).round() / 100;
    return diff.abs() < 0.005
        ? '已达到目标价'
        : '已达标 · 低于目标 ${formatPriceAmount(diff)}';
  }
  return '距目标还差 ${formatPriceAmount(s.gapToTarget)}';
}

/// 从服务端 item map 构建 PriceStats（优先用 stats.history；没有则回退 price_history_json）。
PriceStats priceStatsFromItem(Map<String, dynamic> item) {
  final stats = item['stats'];
  if (stats is Map) {
    final h = stats['history'];
    return computePriceStats(h, stats['target_price'] ?? item['target_price']);
  }
  return computePriceStats(item['price_history_json'], item['target_price']);
}

/// 从服务端 item map 读取关键字段。
String priceItemTitle(dynamic item) =>
    (item is Map ? (item['title'] ?? item['name'] ?? '未命名心愿') : '未命名心愿')
        .toString();
String? priceItemBarcode(dynamic item) {
  if (item is! Map) return null;
  final b = item['barcode']?.toString().trim();
  return (b == null || b.isEmpty) ? null : b;
}

String? priceItemPlatform(dynamic item) {
  if (item is! Map) return null;
  final p = item['platform']?.toString().trim();
  return (p == null || p.isEmpty) ? null : p;
}

String? priceItemProductUrl(dynamic item) {
  if (item is! Map) return null;
  final u = item['product_url']?.toString().trim();
  return (u == null || u.isEmpty) ? null : u;
}

String? priceItemImageUrl(dynamic item) {
  if (item is! Map) return null;
  final u = item['image_url']?.toString().trim();
  return (u == null || u.isEmpty) ? null : u;
}

/// 常见电商 / 分享口令域名关键词（用于打开弹窗时检测剪贴板是否含商品链接）。
const List<String> kEcommerceLinkKeywords = <String>[
  'taobao.com',
  'tmall.com',
  'tb.cn',
  'jd.com',
  '3.cn',
  'pinduoduo.com',
  'yangkeduo.com',
  'douyin.com',
  'jinritemai.com',
  'goofish.com',
  '2.taobao.com',
  'xianyu',
  '1688.com',
  'sm.cn',
  'vip.com',
  'samsclub',
  'hema',
];

/// 从文本中提取第一个 http(s) URL；没有返回 null。
String? extractFirstUrl(String text) {
  final m = RegExp(r'https?://[^\s\u4e00-\u9fa5，。；、！!（）()【】]+')
      .firstMatch(text);
  if (m == null) return null;
  return m.group(0)?.replaceAll(RegExp(r'[，。；、！!）)\]】]+$'), '');
}

/// 文本是否像电商商品链接/分享文案（含常见电商域名，或含平台名 + 链接/淘口令特征）。
bool looksLikeEcommerceLinkText(String text) {
  final t = text.trim();
  if (t.isEmpty) return false;
  final lower = t.toLowerCase();
  for (final k in kEcommerceLinkKeywords) {
    if (lower.contains(k)) return true;
  }
  final hasPlatformName = const [
    '淘宝',
    '天猫',
    '京东',
    '拼多多',
    '抖音',
    '闲鱼',
    '盒马',
    '山姆',
  ].any(t.contains);
  if (!hasPlatformName) return false;
  return lower.contains('http') ||
      t.contains('￥') ||
      t.contains('淘口令') ||
      t.contains('复制') ||
      t.contains('打开');
}

/// 错误类型：message 永远是可展示给用户的中文文案，不携带请求头/密钥。
class PriceApiException implements Exception {
  PriceApiException(this.statusCode, this.message);
  final int statusCode;
  final String message;

  @override
  String toString() => message;
}

typedef PriceConfig = ({String baseUrl, String apiKey});
typedef PriceConfigLoader = Future<PriceConfig?> Function();

Future<PriceConfig?> _loadConfigFromPrefs() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final url = (prefs.getString('server_url') ?? '').trim().replaceAll(
      RegExp(r'/+$'),
      '',
    );
    final key = (prefs.getString('api_key') ?? '').trim();
    if (url.isEmpty) return null;
    return (baseUrl: url, apiKey: key);
  } catch (_) {
    return null;
  }
}

/// 价格追踪 API 客户端。
class PriceService {
  PriceService({
    http.Client? client,
    PriceConfigLoader? configLoader,
    VisionPreprocessService? visionPreprocess,
    this.timeout = const Duration(seconds: 15),
  }) : _client = client ?? http.Client(),
       _configLoader = configLoader ?? _loadConfigFromPrefs,
       _preprocess = visionPreprocess ?? VisionPreprocessService();

  static final PriceService instance = PriceService();

  final http.Client _client;
  final PriceConfigLoader _configLoader;
  final VisionPreprocessService _preprocess;
  final Duration timeout;

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, dynamic>? body,
    Duration? requestTimeout,
  }) async {
    final effectiveTimeout = requestTimeout ?? timeout;
    final cfg = await _configLoader();
    if (cfg == null || cfg.baseUrl.isEmpty) {
      throw PriceApiException(0, '尚未连接服务器，请先在设置中填写服务器地址与访问密钥');
    }
    var uri = Uri.parse('${cfg.baseUrl}$path');
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(queryParameters: {...uri.queryParameters, ...query});
    }
    final headers = <String, String>{
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
      if (cfg.apiKey.isNotEmpty) 'X-API-Key': cfg.apiKey,
    };
    http.Response res;
    try {
      switch (method) {
        case 'GET':
          res = await _client
              .get(uri, headers: headers)
              .timeout(effectiveTimeout);
          break;
        case 'POST':
          res = await _client
              .post(
                uri,
                headers: headers,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(effectiveTimeout);
          break;
        case 'PATCH':
          res = await _client
              .patch(
                uri,
                headers: headers,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(effectiveTimeout);
          break;
        case 'PUT':
          res = await _client
              .put(
                uri,
                headers: headers,
                body: jsonEncode(body ?? const <String, dynamic>{}),
              )
              .timeout(effectiveTimeout);
          break;
        case 'DELETE':
          res = await _client
              .delete(uri, headers: headers)
              .timeout(effectiveTimeout);
          break;
        default:
          throw PriceApiException(0, '不支持的请求方式');
      }
    } on TimeoutException {
      throw PriceApiException(0, '请求超时，请检查服务器连接后重试');
    } on SocketException {
      throw PriceApiException(0, '无法连接服务器，请检查网络后重试');
    } on http.ClientException {
      throw PriceApiException(0, '网络请求失败，请检查服务器连接后重试');
    }
    Map<String, dynamic> decoded = const <String, dynamic>{};
    if (res.bodyBytes.isNotEmpty) {
      try {
        final raw = jsonDecode(utf8.decode(res.bodyBytes));
        if (raw is Map) decoded = Map<String, dynamic>.from(raw);
      } catch (_) {
        // 非 JSON 响应（如网关 502 页面）：下面按状态码给出通用错误
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = (decoded['message'] ?? decoded['error'] ?? '')
          .toString()
          .trim();
      throw PriceApiException(
        res.statusCode,
        msg.isNotEmpty ? msg : _defaultErrorForStatus(res.statusCode),
      );
    }
    return decoded;
  }

  String _defaultErrorForStatus(int status) {
    if (status == 401) return '未授权：访问密钥缺失或无效，请在设置中重新连接服务器';
    if (status == 403) return '没有权限执行该操作';
    if (status == 404) return '记录不存在或已被删除';
    if (status == 429) return '操作过于频繁，请稍后再试';
    if (status >= 500) return '服务器暂时不可用，请稍后重试';
    return '请求失败（HTTP $status）';
  }

  /// 心愿条目列表（含历史价、历史最低、目标价状态）。
  Future<List<Map<String, dynamic>>> listItems() async {
    final res = await _request('GET', '/api/prices/items');
    final raw = res['items'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  /// 新建心愿条目（走通用资源接口 PUT /api/wishlist，仅使用 v1.6/v1.8.1 白名单字段）。
  /// 返回新条目 id；价格请随后用 [recordPrice] 写入，历史才会进入规范价史。
  Future<String> createWishItem({
    required String title,
    String? platform,
    String? barcode,
    num? targetPrice,
    String? productUrl,
    String? imageUrl,
  }) async {
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty) throw PriceApiException(400, '请填写心愿名称');
    final id = 'wish_${DateTime.now().microsecondsSinceEpoch}';
    final cleanProductUrl = productUrl?.trim() ?? '';
    final cleanImageUrl = imageUrl?.trim() ?? '';
    await _request(
      'PUT',
      '/api/wishlist',
      body: {
        'id': id,
        'title': cleanTitle,
        'status': 'watching',
        'price_source': 'manual',
        if (platform != null && platform.trim().isNotEmpty)
          'platform': platform.trim(),
        if (barcode != null && barcode.trim().isNotEmpty)
          'barcode': barcode.trim(),
        if (cleanProductUrl.isNotEmpty) 'product_url': cleanProductUrl,
        if (cleanImageUrl.isNotEmpty) 'image_url': cleanImageUrl,
        'target_price': ?targetPrice,
      },
    );
    return id;
  }

  /// v1.8.1 链接驱动追价：解析粘贴的商品链接/分享文案。
  /// 返回 { ok, url, platform, title, price, image_url, source, warnings }。
  Future<Map<String, dynamic>> parseLink(String text) async {
    final t = text.trim();
    if (t.isEmpty) throw PriceApiException(400, '请粘贴商品链接或分享文案');
    return _request(
      'POST',
      '/api/prices/parse-link',
      body: {'text': t},
      requestTimeout: const Duration(seconds: 10),
    );
  }

  /// 记录一条价格。二选一：[itemId] 或 [barcode]（条码只在当前成员自己的条目里匹配）。
  Future<Map<String, dynamic>> recordPrice({
    String? itemId,
    String? barcode,
    required num price,
    String source = 'manual',
    String? note,
    String? at,
  }) async {
    final body = <String, dynamic>{
      'price': price,
      'source': normalizePriceSourceValue(source),
      if (itemId != null && itemId.trim().isNotEmpty) 'item_id': itemId.trim(),
      if (barcode != null && barcode.trim().isNotEmpty)
        'barcode': barcode.trim(),
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      if (at != null && at.trim().isNotEmpty) 'at': at.trim(),
    };
    return _request('POST', '/api/prices/record', body: body);
  }

  /// 单个条目的详情（含 stats）。
  Future<Map<String, dynamic>?> itemDetail(String id) async {
    final res = await _request(
      'GET',
      '/api/prices/items/${Uri.encodeComponent(id)}',
    );
    final item = res['item'];
    return item is Map ? Map<String, dynamic>.from(item) : null;
  }

  /// 更新条目：标题 / 条码 / 目标价 / 清空目标价 / 价格来源 / 商品链接 / 封面图。
  /// [productUrl] / [imageUrl] 传空字符串表示清空（服务端按 null 处理）。
  Future<Map<String, dynamic>> updateItem(
    String id, {
    String? title,
    Object? barcode,
    num? targetPrice,
    bool clearTarget = false,
    String? priceSource,
    String? productUrl,
    String? imageUrl,
  }) async {
    final body = <String, dynamic>{
      'title': ?title,
      'barcode': ?barcode,
      'target_price': ?targetPrice,
      if (clearTarget) 'clear_target': true,
      if (priceSource != null)
        'price_source': normalizePriceSourceValue(priceSource),
      if (productUrl != null)
        'product_url': productUrl.trim().isEmpty ? null : productUrl.trim(),
      if (imageUrl != null)
        'image_url': imageUrl.trim().isEmpty ? null : imageUrl.trim(),
    };
    return _request(
      'PATCH',
      '/api/prices/items/${Uri.encodeComponent(id)}',
      body: body,
    );
  }

  /// 删除一条价格记录（index / at / price 三选一）；返回 {item, removed, history}。
  Future<Map<String, dynamic>> deleteRecord(
    String itemId, {
    int? index,
    String? at,
    num? price,
  }) async {
    final q = <String, String>{
      if (index != null) 'index': '$index',
      if (at != null && at.trim().isNotEmpty) 'at': at.trim(),
      if (price != null) 'price': price.toString(),
    };
    return _request(
      'DELETE',
      '/api/prices/items/${Uri.encodeComponent(itemId)}/history',
      query: q,
    );
  }

  /// 按条码查当前成员的本地价史（只返回自己的条目；查不到时 items 为空、不报错）。
  Future<Map<String, dynamic>> historyByBarcode(String barcode) async {
    final b = barcode.trim();
    if (b.isEmpty) throw PriceApiException(400, '请输入条码');
    return _request('GET', '/api/prices/barcode/${Uri.encodeComponent(b)}');
  }

  /// 目标价提醒列表与未读数。
  Future<({List<Map<String, dynamic>> alerts, int unread})> listAlerts({
    bool unreadOnly = false,
  }) async {
    final res = await _request(
      'GET',
      '/api/prices/alerts',
      query: unreadOnly ? const {'unread': '1'} : null,
    );
    final raw = res['alerts'];
    final list = raw is List
        ? raw.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
        : <Map<String, dynamic>>[];
    final unread = res['unread'] is num
        ? (res['unread'] as num).toInt()
        : list.where((a) => a['read_at'] == null).length;
    return (alerts: list, unread: unread);
  }

  Future<void> markAlertRead(String alertId) async {
    await _request(
      'POST',
      '/api/prices/alerts/${Uri.encodeComponent(alertId)}/read',
    );
  }

  Future<int> markAllAlertsRead() async {
    final res = await _request('POST', '/api/prices/alerts/read-all');
    return res['updated'] is num ? (res['updated'] as num).toInt() : 0;
  }

  /// 把当前成员旧格式价史迁移为规范格式（幂等，返回更新条数）。
  Future<int> migrateHistory() async {
    final res = await _request('POST', '/api/prices/migrate-history');
    return res['updated'] is num ? (res['updated'] as num).toInt() : 0;
  }

  /// 截图识价：只识别字段、不落库；客户端确认后再调 [recordPrice]。
  /// [imageBase64] 可带 data URL 前缀；[mime] 默认 image/jpeg。
  /// 上传前先在本机 OCR 判定内容；失败/无法判定/命中敏感内容都不上传云端。
  Future<Map<String, dynamic>> recognizePrice({
    required String imageBase64,
    String mime = 'image/jpeg',
  }) async {
    final raw = imageBase64.trim();
    final comma = raw.indexOf(',');
    final b64 = raw.startsWith('data:') && comma >= 0
        ? raw.substring(comma + 1)
        : raw;
    final Uint8List bytes;
    try {
      bytes = base64Decode(b64.trim());
    } on FormatException {
      throw PriceApiException(400, '图片内容无法解析，请重新选择图片或手动录入价格');
    }
    if (bytes.isEmpty) {
      throw PriceApiException(400, '未读取到图片内容，请重新选择图片或手动录入价格');
    }
    final precheck = await precheckClientImageForCloud(
      _preprocess,
      bytes,
      name: 'price',
      mimeType: mime,
    );
    if (!precheck.allowed) {
      throw PriceApiException(
        422,
        precheck.reason ?? '图片未通过本机安全预检，不会上传云端模型。请手动录入价格。',
      );
    }
    return _request(
      'POST',
      '/api/prices/recognize',
      body: {'image_base64': imageBase64, 'mime': mime},
    );
  }
}
