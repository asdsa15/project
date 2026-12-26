// LifeOS v1.6 客户端测试：
//  1. 价格追踪纯函数（正数校验 / 来源规范 / 旧格式价史兼容 / 当前价·历史最低·目标价状态）；
//  2. PriceService HTTP 协议（MockClient）：请求头、路径、请求体、错误文案（不回显密钥）；
//  3. 组件与交互：PriceTrackerTile / PriceSparkline / WishlistPage（加价格记录含非法价格校验、
//     截图来源、到目标价提醒提示）+ 按条码查本地价史；
//  4. 油价来源/时效/调价提示纯函数（oil_price_card：live 源名 / stale / static 兜底不得伪装实时）；
//  5. 天气：服务端缓存响应解析（stale / 服务端缓存新鲜度文案）、优先服务端缓存、失败降级旧直连、
//     密钥只进请求头不进 URL、旧缓存不被失败覆盖。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/pages/wishlist_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/price_service.dart';
import 'package:lifeos_app/services/weather_service.dart';
import 'package:lifeos_app/widgets/oil_price_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_boundary_test_helpers.dart';

// ---------------------------------------------------------------------------
// 公共夹具
// ---------------------------------------------------------------------------

const _iso1 = '2026-01-05T08:00:00.000Z';
const _iso2 = '2026-02-10T08:00:00.000Z';
const _iso3 = '2026-03-15T08:00:00.000Z';

Map<String, dynamic> _pt(
  String at,
  num price, {
  String source = 'manual',
  String? note,
}) => {'at': at, 'price': price, 'source': source, 'note': ?note};

/// 构造与 server PriceItemSummary 一致的心愿摘要（含 stats）。
Map<String, dynamic> _summary({
  String id = 'wish_1',
  String title = '机械键盘',
  String? platform = '京东',
  String? barcode = '6901234567890',
  num? targetPrice = 199,
  required List<Map<String, dynamic>> history,
}) {
  final pts = parsePriceHistoryList(history);
  final stats = computePriceStats(
    pts.map((p) => p.toJson()).toList(),
    targetPrice,
  );
  return <String, dynamic>{
    'id': id,
    'title': title,
    'url': null,
    'platform': platform,
    'barcode': barcode,
    'status': 'watching',
    'current_price': stats.current,
    'target_price': targetPrice,
    'price_source': stats.latestSource,
    'last_checked_at': null,
    'updated_at': _iso3,
    'stats': <String, dynamic>{
      'current': stats.current,
      'current_at': stats.currentAt,
      'lowest': stats.lowest,
      'lowest_at': stats.lowestAt,
      'count': stats.count,
      'target_price': targetPrice,
      'at_target': stats.atTarget,
      'gap_to_target': stats.gapToTarget,
      'latest_source': stats.latestSource,
      'history': pts.map((p) => p.toJson()).toList(),
    },
  };
}

http.Response _json(Object payload, {int status = 200}) => http.Response(
  jsonEncode(payload),
  status,
  headers: const {'content-type': 'application/json; charset=utf-8'},
);

Widget _wrap(Widget child, {ThemeData? theme}) => MaterialApp(
  theme: theme ?? ThemeData(useMaterial3: true),
  home: Scaffold(body: child),
);

PriceService _service(MockClient client) => PriceService(
  client: client,
  configLoader: () async =>
      (baseUrl: 'https://lifeos.test', apiKey: 'test-key-123'),
  // 识价会先做本机 OCR 预检：测试注入允许上传的小票识别结果，不依赖真实 ML Kit。
  visionPreprocess: allowedVisionPreprocess(),
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  // =========================================================================
  // 1. 价格纯函数
  // =========================================================================
  group('价格追踪·纯函数', () {
    test('正数价格校验与金额格式化', () {
      expect(parsePositivePriceValue(12), 12.0);
      expect(parsePositivePriceValue('¥1,299.50'), 1299.5);
      expect(parsePositivePriceValue('￥ 88.8 元'), 88.8);
      expect(parsePositivePriceValue('1299.567'), 1299.57);
      expect(parsePositivePriceValue(0), isNull);
      expect(parsePositivePriceValue(-5), isNull);
      expect(parsePositivePriceValue('abc'), isNull);
      expect(parsePositivePriceValue(''), isNull);
      expect(parsePositivePriceValue(null), isNull);
      expect(parsePositivePriceValue(double.nan), isNull);
      expect(parsePositivePriceValue(double.infinity), isNull);
      expect(parsePositivePriceValue(1e12), isNull, reason: '异常大数视为非法');

      expect(formatPriceAmount(12.5), '¥12.50');
      expect(formatPriceAmount('19.9'), '¥19.90');
      expect(formatPriceAmount(null), '—');
      expect(formatPriceAmount(-1), '—');
    });

    test('价格来源枚举与别名归一（与服务端一致）', () {
      expect(kPriceSources, ['manual', 'screenshot', 'scan', 'import']);
      expect(normalizePriceSourceValue('manual'), 'manual');
      expect(normalizePriceSourceValue('SCREENSHOT'), 'screenshot');
      expect(normalizePriceSourceValue('image'), 'screenshot');
      expect(normalizePriceSourceValue('ocr'), 'screenshot');
      expect(normalizePriceSourceValue('photo'), 'screenshot');
      expect(normalizePriceSourceValue('barcode'), 'scan');
      expect(normalizePriceSourceValue('scan_code'), 'scan');
      expect(normalizePriceSourceValue('import'), 'import');
      expect(normalizePriceSourceValue('unknown-x'), 'manual');
      expect(normalizePriceSourceValue(null), 'manual');

      expect(priceSourceLabel('manual'), '手动录入');
      expect(priceSourceLabel('screenshot'), '截图识价');
      expect(priceSourceLabel('scan'), '扫码');
      expect(priceSourceLabel('import'), '导入');
      expect(priceSourceLabel('weird'), '手动录入');
    });

    test('时间展示：同年 MM-DD HH:mm / 跨年带年份', () {
      final at = DateTime(2026, 3, 5, 12, 7);
      final iso = at.toIso8601String();
      expect(formatPriceTime(iso, now: DateTime(2026, 6, 1)), '03-05 12:07');
      expect(
        formatPriceTime(iso, now: DateTime(2027, 1, 1)),
        '2026-03-05 12:07',
      );
      expect(formatPriceTime('not-a-date'), 'not-a-date');
      expect(formatPriceTime(null), '');
    });

    test('旧格式价史兼容：date/amount、time/p、数字数组、包裹对象、手写文本、JSON 字符串', () {
      // 旧对象数组：date + amount，按时间升序输出，来源回退 manual。
      final legacy = parsePriceHistoryList([
        {'date': '2025-12-01', 'amount': '¥209.00'},
        {'at': _iso1, 'price': 219, 'source': 'screenshot', 'note': ' 首发价 '},
      ]);
      expect(legacy, hasLength(2));
      expect(legacy.first.price, 209.0);
      expect(legacy.first.source, 'manual');
      expect(legacy.first.atTime!.isUtc, isTrue);
      expect(legacy.last.price, 219.0);
      expect(legacy.last.source, 'screenshot');
      expect(legacy.last.note, '首发价');

      // 旧字段名 time/p/memo。
      final loose = parsePriceHistoryList([
        {'time': _iso2, 'p': 188.5, 'memo': '百亿补贴'},
      ]);
      expect(loose.single.price, 188.5);
      expect(loose.single.note, '百亿补贴');

      // 裸数字数组：没有时间信息时放在最早（1970），不冒充最新价。
      final numbers = parsePriceHistoryList([9.9, '10.50', 0, -1, 'bad']);
      expect(numbers.map((p) => p.price).toList(), [9.9, 10.5]);
      expect(
        numbers.every((p) => p.at == DateTime.utc(1970).toIso8601String()),
        isTrue,
      );

      // JSON 字符串（旧库里存的是字符串）。
      final fromString = parsePriceHistoryList(
        jsonEncode([_pt(_iso1, 100), _pt(_iso2, 90, source: 'import')]),
      );
      expect(fromString.map((p) => p.price).toList(), [100, 90]);
      expect(fromString.last.source, 'import');

      // 包裹对象。
      expect(
        parsePriceHistoryList({
          'history': [_pt(_iso1, 5)],
        }).single.price,
        5.0,
      );
      expect(
        parsePriceHistoryList({
          'price_history_json': jsonEncode([_pt(_iso1, 6)]),
        }).single.price,
        6.0,
      );
      expect(
        parsePriceHistoryList({'date': '2026-01-01', 'price': 7}).single.price,
        7.0,
      );

      // 手写文本 `价格@时间; ...`。
      final handWritten = parsePriceHistoryList(
        '9.9@2026-01-01T00:00:00Z; 10.5@2026-01-02T00:00:00Z',
      );
      expect(handWritten.map((p) => p.price).toList(), [9.9, 10.5]);
      expect(handWritten.first.at, '2026-01-01T00:00:00.000Z');

      // 空/非法输入。
      expect(parsePriceHistoryList(null), isEmpty);
      expect(parsePriceHistoryList(''), isEmpty);
      expect(parsePriceHistoryList('not json at all'), isEmpty);
      expect(
        parsePriceHistoryList([
          {'price': 0},
          {'price': 'x'},
          'bad',
        ]),
        isEmpty,
      );
    });

    test('当前价 / 历史最低 / 目标价状态（与服务端同口径）', () {
      final stats = computePriceStats([
        _pt(_iso2, 209),
        _pt(_iso1, 219),
        _pt(_iso3, 189, source: 'screenshot'),
      ], 199);
      expect(stats.count, 3);
      expect(stats.current, 189.0);
      expect(stats.currentAt, _iso3);
      expect(stats.lowest, 189.0);
      expect(stats.lowestAt, _iso3);
      expect(stats.targetPrice, 199.0);
      expect(stats.atTarget, isTrue);
      expect(stats.gapToTarget, -10.0);
      expect(stats.latestSource, 'screenshot');
      expect(stats.latestSourceLabel, '截图识价');
      expect(targetStatusText(stats), '已达标 · 低于目标 ¥10.00');

      // 历史最低出现在更早时间：当前价高于目标价 → 未达标。
      final notYet = computePriceStats([
        _pt(_iso1, 179),
        _pt(_iso2, 219),
        _pt(_iso3, 205),
      ], 199);
      expect(notYet.current, 205.0);
      expect(notYet.lowest, 179.0);
      expect(notYet.lowestAt, _iso1);
      expect(notYet.atTarget, isFalse);
      expect(notYet.gapToTarget, 6.0);
      expect(targetStatusText(notYet), '距目标还差 ¥6.00');

      // 恰好等于目标价。
      final exact = computePriceStats([_pt(_iso1, 199)], 199);
      expect(exact.atTarget, isTrue);
      expect(exact.gapToTarget, 0.0);
      expect(targetStatusText(exact), '已达到目标价');

      // 未设目标价 / 还没记录。
      expect(
        targetStatusText(computePriceStats([_pt(_iso1, 10)], null)),
        '未设目标价',
      );
      expect(targetStatusText(computePriceStats([], 199)), '还没有价格记录');
      expect(computePriceStats([], 199).atTarget, isFalse);
      expect(computePriceStats('garbage', 'bad').targetPrice, isNull);
    });

    test('从服务端 item 摘要读取统计与字段', () {
      final item = _summary(
        history: [_pt(_iso1, 219), _pt(_iso2, 209)],
        targetPrice: 199,
      );
      final stats = priceStatsFromItem(item);
      expect(stats.current, 209.0);
      expect(stats.lowest, 209.0);
      expect(stats.atTarget, isFalse);
      expect(stats.gapToTarget, 10.0);
      expect(targetStatusText(stats), '距目标还差 ¥10.00');
      expect(priceItemTitle(item), '机械键盘');
      expect(priceItemBarcode(item), '6901234567890');
      expect(priceItemPlatform(item), '京东');
      expect(priceItemTitle(null), '未命名心愿');
      expect(priceItemBarcode({'barcode': '  '}), isNull);
      // 没有 stats 时回退 price_history_json。
      final fallback = priceStatsFromItem({
        'title': '旧条目',
        'target_price': 50,
        'price_history_json': jsonEncode([_pt(_iso1, 60)]),
      });
      expect(fallback.current, 60.0);
      expect(fallback.targetPrice, 50.0);
    });
  });

  // =========================================================================
  // 2. PriceService HTTP 协议
  // =========================================================================
  group('PriceService·HTTP（MockClient）', () {
    test('列表/提醒：带 X-API-Key 头、正确解析 items 与 unread', () async {
      final seen = <http.Request>[];
      final client = MockClient((req) async {
        seen.add(req);
        if (req.method == 'GET' && req.url.path == '/api/prices/items') {
          return _json({
            'items': [
              _summary(history: [_pt(_iso1, 219), _pt(_iso2, 209)]),
            ],
            'unread_alerts': 1,
            'unread_by_item': {'wish_1': 1},
          });
        }
        if (req.method == 'GET' && req.url.path == '/api/prices/alerts') {
          return _json({
            'alerts': [
              {
                'id': 'alert_1',
                'item_id': 'wish_1',
                'title': '机械键盘',
                'message': '已到目标价',
                'price': 189,
                'target_price': 199,
                'created_at': _iso3,
                'read_at': null,
              },
            ],
            'unread': 1,
          });
        }
        return _json({'error': 'not_found'}, status: 404);
      });
      final svc = _service(client);
      final items = await svc.listItems();
      expect(items, hasLength(1));
      expect(items.single['title'], '机械键盘');
      expect(priceStatsFromItem(items.single).current, 209.0);

      final alerts = await svc.listAlerts();
      expect(alerts.unread, 1);
      expect(alerts.alerts.single['id'], 'alert_1');
      expect(alerts.alerts.single['read_at'], isNull);

      expect(seen, hasLength(2));
      for (final r in seen) {
        expect(r.headers['X-API-Key'], 'test-key-123');
        expect(r.headers['Accept'], 'application/json');
        expect(
          r.url.toString(),
          isNot(contains('test-key-123')),
          reason: '密钥只放请求头，不拼进 URL',
        );
      }
      expect(seen.last.url.queryParameters['unread'], isNull);
      final unreadOnly = await svc
          .listAlerts(unreadOnly: true)
          .then((v) => v.unread);
      expect(unreadOnly, 1);
      expect(seen.last.url.queryParameters['unread'], '1');
    });

    test('记录价格：规范请求体（item_id/来源/备注）并读取 alert_created', () async {
      final seen = <http.Request>[];
      final client = MockClient((req) async {
        seen.add(req);
        return _json({
          'ok': true,
          'record': _pt(_iso3, 189, source: 'screenshot', note: '券后价'),
          'at_target': true,
          'alert_created': true,
          'alert': {'id': 'alert_9'},
          'history': [_pt(_iso1, 219), _pt(_iso3, 189, source: 'screenshot')],
        }, status: 201);
      });
      final svc = _service(client);
      final res = await svc.recordPrice(
        itemId: 'wish_1',
        price: 189,
        source: 'image',
        note: ' 券后价 ',
      );
      expect(res['alert_created'], isTrue);
      expect(res['at_target'], isTrue);
      expect(seen.single.method, 'POST');
      expect(seen.single.url.path, '/api/prices/record');
      final body = jsonDecode(seen.single.body) as Map<String, dynamic>;
      expect(body['item_id'], 'wish_1');
      expect(body['price'], 189);
      expect(body['source'], 'screenshot', reason: '别名 image 归一为 screenshot');
      expect(body['note'], '券后价');
      expect(body.containsKey('barcode'), isFalse);
      expect(body.containsKey('at'), isFalse);

      // 按条码记录：带 barcode、不带 item_id。
      await svc.recordPrice(
        barcode: '6901234567890',
        price: 12.5,
        source: 'scan',
      );
      final body2 = jsonDecode(seen.last.body) as Map<String, dynamic>;
      expect(body2['barcode'], '6901234567890');
      expect(body2['source'], 'scan');
      expect(body2.containsKey('item_id'), isFalse);
    });

    test('PATCH 更新条码/目标价/清空目标价/来源；DELETE 删记录；条码查询 URL 编码', () async {
      final seen = <http.Request>[];
      final client = MockClient((req) async {
        seen.add(req);
        if (req.method == 'PATCH')
          return _json({
            'item': _summary(history: [_pt(_iso1, 219)]),
          });
        if (req.method == 'DELETE')
          return _json({
            'ok': true,
            'removed': _pt(_iso1, 219),
            'item': _summary(history: []),
          });
        if (req.url.path.startsWith('/api/prices/barcode/')) {
          return _json({
            'ok': true,
            'barcode': req.url.pathSegments.last,
            'items': [],
            'history': [],
            'current': null,
            'lowest': null,
            'lowest_at': null,
            'count': 0,
          });
        }
        if (req.url.path == '/api/prices/items/wish_1')
          return _json({
            'item': _summary(history: [_pt(_iso1, 219)]),
          });
        if (req.url.path == '/api/prices/alerts/read-all')
          return _json({'ok': true, 'updated': 3});
        return _json({'error': 'not_found'}, status: 404);
      });
      final svc = _service(client);

      await svc.updateItem(
        'wish_1',
        targetPrice: 199,
        priceSource: 'import',
        barcode: '6901234567890',
      );
      expect(seen.last.method, 'PATCH');
      expect(seen.last.url.path, '/api/prices/items/wish_1');
      var body = jsonDecode(seen.last.body) as Map<String, dynamic>;
      expect(body, {
        'barcode': '6901234567890',
        'target_price': 199,
        'price_source': 'import',
      });

      await svc.updateItem('wish_1', clearTarget: true, barcode: '');
      body = jsonDecode(seen.last.body) as Map<String, dynamic>;
      expect(body['clear_target'], isTrue);
      expect(body['barcode'], '');
      expect(body.containsKey('target_price'), isFalse);
      expect(body.containsKey('price_source'), isFalse);

      await svc.deleteRecord('wish_1', index: 1);
      expect(seen.last.method, 'DELETE');
      expect(seen.last.url.path, '/api/prices/items/wish_1/history');
      expect(seen.last.url.queryParameters, {'index': '1'});

      await svc.deleteRecord('wish_1', at: _iso2, price: 209.5);
      expect(seen.last.url.queryParameters['at'], _iso2);
      expect(seen.last.url.queryParameters['price'], '209.5');

      final detail = await svc.itemDetail('wish_1');
      expect(detail!['id'], 'wish_1');
      expect(detail['stats'], isA<Map>());

      await expectLater(
        svc.historyByBarcode('  '),
        throwsA(
          isA<PriceApiException>().having(
            (e) => e.statusCode,
            'statusCode',
            400,
          ),
        ),
      );
      final byBarcode = await svc.historyByBarcode('690/123 456');
      expect(byBarcode['ok'], isTrue);
      expect(
        seen.last.url.path,
        '/api/prices/barcode/${Uri.encodeComponent('690/123 456')}',
      );

      expect(await svc.markAllAlertsRead(), 3);
      expect(seen.last.url.path, '/api/prices/alerts/read-all');
    });

    test('提醒已读/迁移/截图识价/新建心愿（PUT /api/wishlist）', () async {
      final seen = <http.Request>[];
      final client = MockClient((req) async {
        seen.add(req);
        final p = req.url.path;
        if (p == '/api/prices/alerts/alert_1/read')
          return _json({
            'ok': true,
            'alert': {'id': 'alert_1', 'read_at': _iso3},
          });
        if (p == '/api/prices/alerts/read-all')
          return _json({'ok': true, 'updated': 2});
        if (p == '/api/prices/migrate-history')
          return _json({'ok': true, 'updated': 1, 'scanned': 3});
        if (p == '/api/prices/recognize') {
          return _json({
            'ok': true,
            'fields': {
              'title': '机械键盘',
              'price': 189.0,
              'barcode': '6901234567890',
              'platform': '京东',
            },
            'local_matches': [],
          });
        }
        if (p == '/api/wishlist') return _json({'ok': true, 'id': 'wish_x'});
        return _json({'error': 'not_found'}, status: 404);
      });
      final svc = _service(client);

      await svc.markAlertRead('alert_1');
      expect(seen.last.method, 'POST');
      expect(seen.last.url.path, '/api/prices/alerts/alert_1/read');

      expect(await svc.markAllAlertsRead(), 2);
      expect(await svc.migrateHistory(), 1);

      final rec = await svc.recognizePrice(
        imageBase64: 'data:image/png;base64,AAAA',
        mime: 'image/png',
      );
      expect(rec['fields']['price'], 189.0);
      final recBody = jsonDecode(seen.last.body) as Map<String, dynamic>;
      expect(recBody['image_base64'], 'data:image/png;base64,AAAA');
      expect(recBody['mime'], 'image/png');

      final id = await svc.createWishItem(
        title: ' 机械键盘 ',
        platform: '京东',
        barcode: '6901234567890',
        targetPrice: 199,
      );
      expect(id, startsWith('wish_'));
      expect(seen.last.method, 'PUT');
      expect(seen.last.url.path, '/api/wishlist');
      final body = jsonDecode(seen.last.body) as Map<String, dynamic>;
      expect(body['id'], id);
      expect(body['title'], '机械键盘');
      expect(body['status'], 'watching');
      expect(body['price_source'], 'manual');
      expect(body['platform'], '京东');
      expect(body['barcode'], '6901234567890');
      expect(body['target_price'], 199);
      await expectLater(
        svc.createWishItem(title: '   '),
        throwsA(
          isA<PriceApiException>().having(
            (e) => e.statusCode,
            'statusCode',
            400,
          ),
        ),
      );
    });

    test('错误处理：服务端 message 透传 / 非 JSON 5xx 通用文案 / 未配置 / 网络异常（不含密钥）', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        if (req.url.path == '/api/prices/items/wish_1') {
          return _json({
            'error': 'invalid_target_price',
            'message': '目标价必须是大于 0 的有效金额',
          }, status: 400);
        }
        if (req.url.path == '/api/prices/items') {
          return http.Response('<html>502 Bad Gateway</html>', 502);
        }
        if (req.url.path == '/api/prices/alerts') {
          throw http.ClientException('Connection closed');
        }
        if (req.url.path == '/api/prices/migrate-history') {
          return _json({}, status: 401);
        }
        if (req.url.path == '/api/prices/recognize') {
          return _json({}, status: 403);
        }
        return _json({'error': 'not_found'}, status: 404);
      });
      final svc = _service(client);

      await expectLater(
        svc.updateItem('wish_1', targetPrice: 0),
        throwsA(
          isA<PriceApiException>()
              .having((e) => e.statusCode, 'statusCode', 400)
              .having((e) => e.message, 'message', '目标价必须是大于 0 的有效金额'),
        ),
      );
      await expectLater(
        svc.listItems(),
        throwsA(
          isA<PriceApiException>()
              .having((e) => e.statusCode, 'statusCode', 502)
              .having((e) => e.message, 'message', '服务器暂时不可用，请稍后重试'),
        ),
      );
      await expectLater(
        svc.listAlerts(),
        throwsA(
          isA<PriceApiException>()
              .having((e) => e.statusCode, 'statusCode', 0)
              .having((e) => e.message, 'message', '网络请求失败，请检查服务器连接后重试'),
        ),
      );
      await expectLater(
        svc.migrateHistory(),
        throwsA(
          isA<PriceApiException>()
              .having((e) => e.statusCode, 'statusCode', 401)
              .having(
                (e) => e.message,
                'message',
                '未授权：访问密钥缺失或无效，请在设置中重新连接服务器',
              ),
        ),
      );
      await expectLater(
        svc.recognizePrice(imageBase64: 'AAAA'),
        throwsA(
          isA<PriceApiException>()
              .having((e) => e.statusCode, 'statusCode', 403)
              .having((e) => e.message, 'message', '没有权限执行该操作'),
        ),
      );

      // 未配置服务器：不发请求，直接提示。
      var uncalled = 0;
      final offline = PriceService(
        client: MockClient((req) async {
          uncalled++;
          return _json({});
        }),
        configLoader: () async => null,
      );
      await expectLater(
        offline.listItems(),
        throwsA(
          isA<PriceApiException>()
              .having((e) => e.statusCode, 'statusCode', 0)
              .having(
                (e) => e.message,
                'message',
                '尚未连接服务器，请先在设置中填写服务器地址与访问密钥',
              ),
        ),
      );
      expect(uncalled, 0);
      expect(calls, greaterThanOrEqualTo(3));
      // 403 通用文案（服务端未给 message 时按状态码回退）。
      final forbidden = PriceService(
        client: MockClient((req) async => _json({}, status: 403)),
        configLoader: () async => (baseUrl: 'https://lifeos.test', apiKey: 'k'),
      );
      await expectLater(
        forbidden.listItems(),
        throwsA(
          isA<PriceApiException>()
              .having((e) => e.statusCode, 'statusCode', 403)
              .having((e) => e.message, 'message', '没有权限执行该操作'),
        ),
      );
    });
  });

  // =========================================================================
  // 3. 组件与交互
  // =========================================================================
  group('价格追踪·组件', () {
    testWidgets('PriceSparkline：少于 2 点显示提示，2 点以上手绘不抛异常', (tester) async {
      await tester.pumpWidget(
        _wrap(const PriceSparkline(points: [], width: 104, height: 36)),
      );
      expect(find.text('走势：再记 1 次价格后显示'), findsOneWidget);

      await tester.pumpWidget(
        _wrap(
          PriceSparkline(
            points: parsePriceHistoryList([_pt(_iso1, 219), _pt(_iso2, 209)]),
            targetPrice: 199,
            width: 104,
            height: 36,
          ),
        ),
      );
      expect(find.text('走势：再记 1 次价格后显示'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(PriceSparkline),
          matching: find.byType(CustomPaint),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('PriceTrackerTile：当前价/历史最低/目标价/达标徽标/条码/来源', (tester) async {
      final reached = _summary(
        history: [
          _pt(_iso1, 219),
          _pt(_iso2, 189, source: 'screenshot'),
        ],
        targetPrice: 199,
      );
      await tester.pumpWidget(
        _wrap(SingleChildScrollView(child: PriceTrackerTile(item: reached))),
      );
      expect(find.text('机械键盘'), findsOneWidget);
      expect(find.text('京东'), findsOneWidget);
      expect(find.text('¥189.00'), findsOneWidget);
      expect(find.text('当前价'), findsOneWidget);
      expect(find.text('历史最低 ¥189.00'), findsOneWidget);
      expect(find.text('目标价 ¥199.00'), findsOneWidget);
      expect(find.text('已达标'), findsOneWidget);
      expect(find.text('已达标 · 低于目标 ¥10.00'), findsOneWidget);
      expect(find.text('条码 6901234567890'), findsOneWidget);
      expect(find.text('截图识价'), findsOneWidget);
      expect(find.text('价史 2 条'), findsOneWidget);
      expect(find.text('加价格记录'), findsOneWidget);
      expect(tester.takeException(), isNull);

      final notYet = _summary(
        history: [_pt(_iso1, 179), _pt(_iso2, 219)],
        targetPrice: 199,
      );
      await tester.pumpWidget(
        _wrap(
          SingleChildScrollView(
            child: PriceTrackerTile(key: const ValueKey('b'), item: notYet),
          ),
        ),
      );
      expect(find.text('¥219.00'), findsOneWidget);
      expect(find.text('历史最低 ¥179.00'), findsOneWidget);
      expect(find.text('距目标还差 ¥20.00'), findsOneWidget);
      expect(find.text('已达标'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('WishlistPage：从服务端加载列表；非法价格被拦截；记录截图来源价达标后提示并刷新', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      var history = <Map<String, dynamic>>[_pt(_iso1, 219), _pt(_iso2, 209)];
      final posts = <Map<String, dynamic>>[];
      final seen = <http.Request>[];
      final client = MockClient((req) async {
        seen.add(req);
        final path = req.url.path;
        if (req.method == 'GET' && path == '/api/prices/items') {
          return _json({
            'items': [_summary(history: history)],
            'unread_alerts': 0,
            'unread_by_item': {},
          });
        }
        if (req.method == 'GET' && path == '/api/prices/alerts') {
          return _json({'alerts': [], 'unread': 0});
        }
        if (req.method == 'POST' && path == '/api/prices/record') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          posts.add(body);
          history = [
            ...history,
            _pt(
              _iso3,
              body['price'] as num,
              source: body['source'] as String,
              note: body['note'] as String?,
            ),
          ];
          return _json({
            'ok': true,
            'record': _pt(
              _iso3,
              body['price'] as num,
              source: body['source'] as String,
            ),
            'at_target': true,
            'alert_created': true,
            'alert': {'id': 'alert_1', 'read_at': null},
            'history': history,
            'item': _summary(history: history),
          }, status: 201);
        }
        return _json({'error': 'not_found'}, status: 404);
      });
      final svc = _service(client);

      await tester.pumpWidget(MaterialApp(home: WishlistPage(service: svc)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('心愿与追价'), findsOneWidget);
      expect(find.text('机械键盘'), findsOneWidget);
      expect(find.text('¥209.00'), findsOneWidget);
      expect(find.text('历史最低 ¥209.00'), findsOneWidget);
      expect(find.text('目标价 ¥199.00'), findsOneWidget);
      expect(find.text('距目标还差 ¥10.00'), findsOneWidget);
      expect(posts, isEmpty);

      // 打开加价格记录对话框。
      await tester.tap(find.text('加价格记录'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('price-input')), findsOneWidget);
      expect(find.text('加价格记录 · 机械键盘'), findsOneWidget);

      // 非法价格 0：客户端拦截，不发请求、不关闭对话框。
      await tester.enterText(find.byKey(const Key('price-input')), '0');
      await tester.tap(find.byKey(const Key('price-save')));
      await tester.pumpAndSettle();
      expect(find.text('请输入大于 0 的价格（最多两位小数）'), findsOneWidget);
      expect(posts, isEmpty);
      expect(find.byKey(const Key('price-input')), findsOneWidget);

      // 修正为 189，选「截图识价」来源，填备注后保存。
      await tester.enterText(find.byKey(const Key('price-input')), '189');
      await tester.tap(find.byKey(const Key('price-source-screenshot')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('price-note-input')), '券后价');
      await tester.tap(find.byKey(const Key('price-save')));
      await tester.pumpAndSettle();

      expect(posts, hasLength(1));
      expect(posts.single['item_id'], 'wish_1');
      expect(posts.single['price'], 189);
      expect(posts.single['source'], 'screenshot');
      expect(posts.single['note'], '券后价');
      expect(find.text('已到目标价！已记录 ¥189.00，并生成一条提醒'), findsOneWidget);
      expect(find.byKey(const Key('price-input')), findsNothing);
      // 写入成功后重新拉取列表：当前价/最低价/达标状态都更新。
      expect(find.text('¥189.00'), findsOneWidget);
      expect(find.text('历史最低 ¥189.00'), findsOneWidget);
      expect(find.text('已达标 · 低于目标 ¥10.00'), findsOneWidget);
      expect(find.text('已达标'), findsOneWidget);
      expect(
        seen
            .where(
              (r) => r.method == 'GET' && r.url.path == '/api/prices/items',
            )
            .length,
        greaterThanOrEqualTo(2),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('WishlistPage：按条码查本地价史（条码输入，不引入扫码依赖）', (tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final summary = _summary(
        history: [
          _pt(_iso1, 219),
          _pt(_iso2, 189, source: 'scan'),
        ],
        targetPrice: 199,
      );
      final client = MockClient((req) async {
        final path = req.url.path;
        if (req.method == 'GET' && path == '/api/prices/items') {
          return _json({
            'items': [summary],
            'unread_alerts': 0,
            'unread_by_item': {},
          });
        }
        if (req.method == 'GET' && path == '/api/prices/alerts') {
          return _json({'alerts': [], 'unread': 0});
        }
        if (req.method == 'GET' &&
            path == '/api/prices/barcode/6901234567890') {
          final s = priceStatsFromItem(summary);
          return _json({
            'ok': true,
            'barcode': '6901234567890',
            'items': [summary],
            'history': s.history.map((p) => p.toJson()).toList(),
            'current': s.current,
            'lowest': s.lowest,
            'lowest_at': s.lowestAt,
            'count': s.count,
          });
        }
        return _json({'error': 'not_found'}, status: 404);
      });
      final svc = _service(client);

      await tester.pumpWidget(MaterialApp(home: WishlistPage(service: svc)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('按条码查本地价史'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('barcode-input')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('barcode-input')),
        '6901234567890',
      );
      await tester.tap(find.byKey(const Key('barcode-confirm')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 列表 tile 与查询结果弹窗各显示一次条码。
      expect(find.text('条码 6901234567890'), findsNWidgets(2));
      expect(find.text('本地记录 2 条 · 当前 ¥189.00 · 历史最低 ¥189.00'), findsOneWidget);
      expect(find.text('关联心愿：机械键盘 · 历史最低 ¥189.00'), findsOneWidget);
      expect(find.byKey(const Key('barcode-record-btn')), findsOneWidget);
    });
  });

  // =========================================================================
  // 4. 油价：来源 / 时效 / 调价提示（oil_price_card 纯函数）
  // =========================================================================
  group('油价来源与时效标注（oil_price_card 纯函数）', () {
    test('live 源：标注来源名与实时抓取，带来源更新时间', () {
      final t = DateTime.now().subtract(const Duration(hours: 1));
      final iso = t.toUtc().toIso8601String();
      final oil = <String, dynamic>{
        'region': '四川',
        'prices': [
          {'grade': '92号', 'price': 7.42},
          {'grade': '95号', 'price': 7.88},
        ],
        'source': 'https://www.qiyoujiage.com/sichuan.shtml',
        'effective_at': '12月10日24时',
        'oil_source': 'qiyoujiage',
        'oil_source_label': '奇游油价网',
        'oil_source_kind': 'live',
        'oil_updated_at': iso,
        'oil_fetched_at': iso,
        'oil_stale': false,
        'oil_fallback': false,
        'adjust_date': '2026-12-24',
        'adjust_source': 'hint',
        'adjust_estimate': true,
        'adjust_days_until': 4,
      };
      expect(isOilV16MetaPresent(oil), isTrue);
      expect(isOilStaticFallback(oil), isFalse);
      expect(oilSourceName(oil), '奇游油价网');
      expect(oilSourceLine(oil), '来源：奇游油价网 · 实时抓取');
      expect(oilSourceLine(oil), isNot(contains('兜底')));
      expect(oilSourceLine(oil), isNot(contains('可能已过时')));
      String two(int v) => v.toString().padLeft(2, '0');
      final local = t.toLocal();
      expect(
        oilUpdatedText(oil),
        '来源更新：${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}',
      );
      final hint = oilAdjustHint(oil);
      expect(hint, contains('调价窗口：2026-12-24 起生效（来源页面提示）'));
      expect(hint, contains('还有 4 天'));
      expect(hint, contains('估算提示，非官方公告，以发改委正式通知为准'));
    });

    test('live 源名映射 / 未知源回退原 key / stale 明确提示可能过时', () {
      expect(kOilSourceLabels['qiyoujiage'], '奇游油价网');
      expect(kOilSourceLabels['youjiacha'], '油价查');
      expect(kOilSourceLabels['xiaoxiongyouhao'], '小熊油耗');
      expect(kOilSourceLabels['static'], '内置兜底参考价');
      final stale = <String, dynamic>{
        'oil_source': 'youjiacha',
        'oil_source_kind': 'live',
        'oil_stale': true,
        'oil_updated_at': _iso2,
      };
      expect(
        isOilStaticFallback(stale),
        isFalse,
        reason: 'stale 的 live 缓存不是 static 兜底',
      );
      expect(oilSourceName(stale), '油价查');
      expect(oilSourceLine(stale), '来源：油价查 · 上次抓取结果，可能已过时');
      expect(oilSourceLine(stale), isNot(contains('实时抓取')));
      expect(oilUpdatedText(stale), contains('来源更新：'));

      final unknown = <String, dynamic>{
        'oil_source': 'some_new_source',
        'oil_source_kind': 'live',
        'oil_stale': false,
      };
      expect(oilSourceName(unknown), 'some_new_source');
      expect(oilSourceLine(unknown), '来源：some_new_source · 实时抓取');

      final labelWins = <String, dynamic>{
        'oil_source': 'youjiacha',
        'oil_source_label': '油价查（自定义）',
        'oil_source_kind': 'live',
        'oil_stale': false,
      };
      expect(oilSourceName(labelWins), '油价查（自定义）');
    });

    test('static 兜底：明确非实时、参考日期，不伪装实时', () {
      final oil = <String, dynamic>{
        'region': '四川',
        'prices': [
          {'grade': '92号', 'price': 7.50},
        ],
        'source': 'static',
        'effective_at': '12月11日',
        'oil_source': 'static',
        'oil_source_kind': 'static',
        'oil_updated_at': '2026-12-11T00:00:00+08:00',
        'oil_fetched_at': '2026-12-20T10:00:00+08:00',
        'oil_stale': true,
        'oil_fallback': true,
        'adjust_date': '2026-12-24',
        'adjust_source': 'estimated',
        'adjust_estimate': true,
        'adjust_days_until': 4,
      };
      expect(isOilStaticFallback(oil), isTrue);
      expect(isOilV16MetaPresent(oil), isTrue);
      expect(oilSourceName(oil), '内置兜底参考价');
      expect(oilSourceLine(oil), '来源：内置兜底参考价 · 静态兜底（非实时，仅供参考）');
      expect(oilSourceLine(oil), isNot(contains('实时抓取')));
      expect(oilUpdatedText(oil), '静态参考日期：2026-12-11');
      final hint = oilAdjustHint(oil);
      expect(hint, contains('调价窗口：2026-12-24 起生效（按 10 工作日规则估算）'));
      expect(hint, contains('还有 4 天'));
      expect(hint, contains('估算提示'));
      // 各兜底标记单独出现也按静态处理；但 stale 单独出现不能当静态（可能是过时的 live 缓存）。
      expect(isOilStaticFallback({'oil_stale': true}), isFalse);
      expect(isOilStaticFallback({'oil_fallback': true}), isTrue);
      expect(isOilStaticFallback({'oil_source': 'static'}), isTrue);
      expect(isOilStaticFallback({'source': 'static'}), isTrue);
      expect(isOilStaticFallback({'oil_source_kind': 'static'}), isTrue);
      // 缺少 label 时回退内置静态名。
      expect(
        oilSourceName({'oil_source': 'static', 'oil_source_kind': 'static'}),
        '内置兜底参考价',
      );
    });

    test('调价窗口：known 已知窗口不标估算；estimated 标 10 工作日规则估算；无线索返回空', () {
      final known = <String, dynamic>{
        'adjust_date': '2026-12-24',
        'adjust_source': 'known',
        'adjust_estimate': false,
        'adjust_days_until': 0,
      };
      final h1 = oilAdjustHint(known);
      expect(h1, contains('调价窗口：2026-12-24 起生效（已知窗口）'));
      expect(h1, contains('今天'));
      expect(h1, contains('以官方公告为准'));
      expect(h1, isNot(contains('估算提示')));

      final est = <String, dynamic>{
        'adjust_date': '2026-12-24',
        'adjust_source': 'estimated',
        'adjust_estimate': true,
        'adjust_days_until': -2,
      };
      final h2 = oilAdjustHint(est);
      expect(h2, contains('按 10 工作日规则估算'));
      expect(h2, contains('已过 2 天'));
      expect(h2, contains('估算提示，非官方公告'));

      // 没有 adjust_date：不展示调价提示；没有 days 也不报错。
      expect(oilAdjustHint({'adjust_source': 'estimated'}), '');
      expect(
        oilAdjustHint({
          'adjust_date': '2026-12-24',
          'adjust_source': 'estimated',
          'adjust_estimate': true,
        }),
        isNot(contains('天')),
      );
      // 旧数据只有 source/effective_at：全部空，由旧页脚沿用「来源待核实」，不冒充新来源。
      final legacy = <String, dynamic>{
        'region': '四川',
        'prices': [
          {'grade': '92号', 'price': 7.50},
        ],
        'source': 'https://example.com/oil',
        'effective_at': '12月10日24时',
      };
      expect(isOilV16MetaPresent(legacy), isFalse);
      expect(isOilStaticFallback(legacy), isFalse);
      expect(oilSourceLine(legacy), '');
      expect(oilUpdatedText(legacy), '');
      expect(oilAdjustHint(legacy), '');
    });
  });

  // =========================================================================
  // 5. 天气：服务端缓存响应解析 / 优先走服务端 / 失败降级 / 密钥不泄露
  // =========================================================================
  group('天气·服务端缓存与降级', () {
    tearDown(() {
      WeatherService.resetDebugHooks();
      WeatherService.instance.clearCache();
    });

    test('描述 → 图标类别', () {
      expect(categoryFromWeatherDesc('雷阵雨'), WeatherCategory.thunder);
      expect(categoryFromWeatherDesc('小雪'), WeatherCategory.snow);
      expect(categoryFromWeatherDesc('中雨'), WeatherCategory.rain);
      expect(categoryFromWeatherDesc('雾'), WeatherCategory.fog);
      expect(categoryFromWeatherDesc('阴'), WeatherCategory.cloudy);
      expect(categoryFromWeatherDesc('晴'), WeatherCategory.sun);
      expect(categoryFromWeatherDesc('晴间多云'), WeatherCategory.partlyCloudy);
      expect(categoryFromWeatherDesc('多云'), WeatherCategory.partlyCloudy);
      expect(categoryFromWeatherDesc(''), WeatherCategory.partlyCloudy);
      expect(categoryFromWeatherDesc('Overcast'), WeatherCategory.cloudy);
      expect(categoryFromWeatherDesc('light rain'), WeatherCategory.rain);
    });

    test('parseServerWeatherResponse：有效响应 → WeatherNow；stale 明示可能过时', () {
      final now = DateTime(2026, 12, 20, 9, 30);
      final ok = parseServerWeatherResponse(
        {
          'ok': true,
          'city': 'chengdu',
          'key': 'chengdu|成都|四川',
          'stale': false,
          'cached': true,
          'fetched_at': '2026-12-20T01:20:00.000Z',
          'weather': {
            'city': '成都',
            'tempC': '21.4',
            'feelsLikeC': 22.0,
            'desc': '多云',
            'humidity': '65',
            'windKmph': 9.2,
            'source': 'open-meteo',
          },
        },
        place: '成都',
        region: '四川',
        now: now,
      );
      expect(ok, isNotNull);
      expect(ok!.tempC, 21.4);
      expect(ok.feelsLikeC, 22.0);
      expect(ok.humidity, 65);
      expect(ok.windKph, 9.2);
      expect(ok.condition, '多云');
      expect(ok.category, WeatherCategory.partlyCloudy);
      expect(ok.place, '成都');
      expect(ok.region, '四川');
      expect(ok.source, 'open-meteo');
      expect(ok.fromServerCache, isTrue);
      expect(ok.stale, isFalse);
      expect(ok.fetchedAt, now);
      expect(ok.freshnessNote, '09:30 更新 · 服务端缓存');

      final stale = parseServerWeatherResponse(
        {
          'ok': true,
          'stale': true,
          'weather': {
            'city': '成都',
            'tempC': 18,
            'desc': '小雨',
            'source': 'wttr.in',
          },
        },
        place: '成都',
        region: '四川',
        now: now,
      );
      expect(stale, isNotNull);
      expect(stale!.stale, isTrue);
      expect(stale.category, WeatherCategory.rain);
      expect(stale.condition, '小雨');
      expect(stale.humidity, isNull);
      expect(stale.windKph, isNull);
      expect(stale.source, 'wttr.in');
      expect(stale.freshnessNote, '09:30 更新 · 可能已过时（旧缓存）');
      expect(stale.freshnessNote, contains('可能已过时'));

      // 直连路径（非服务端缓存）保持旧文案。
      final direct = WeatherNow(
        place: '成都',
        region: '四川',
        code: 0,
        condition: '晴',
        category: WeatherCategory.sun,
        tempC: 20,
        fetchedAt: now,
      );
      expect(direct.fromServerCache, isFalse);
      expect(direct.freshnessNote, '09:30 更新');
    });

    test(
      'parseServerWeatherResponse：weather 缺失/温度非法/非 Map → null（交给调用方降级）',
      () {
        expect(parseServerWeatherResponse(null), isNull);
        expect(parseServerWeatherResponse('oops'), isNull);
        expect(
          parseServerWeatherResponse({'ok': false, 'weather': null}),
          isNull,
        );
        expect(parseServerWeatherResponse({'ok': true}), isNull);
        expect(
          parseServerWeatherResponse({
            'ok': true,
            'weather': {'tempC': 'abc', 'desc': '晴'},
          }),
          isNull,
        );
        expect(
          parseServerWeatherResponse({
            'ok': true,
            'weather': {'desc': '晴'},
          }),
          isNull,
        );
        // 数字与字符串温度都接受，最小字段集即可解析。
        final minimal = parseServerWeatherResponse({
          'weather': {'tempC': 12, 'desc': '阴'},
        });
        expect(minimal!.tempC, 12.0);
        expect(minimal.condition, '阴');
        expect(minimal.place, '');
      },
    );

    test('cacheKeyFor / isValidGeo：GPS 坐标与城市 key 隔离', () {
      expect(WeatherService.isValidGeo(30.57, 104.06), isTrue);
      expect(WeatherService.isValidGeo(-90, 180), isTrue);
      expect(WeatherService.isValidGeo(91, 104), isFalse);
      expect(WeatherService.isValidGeo(30, 181), isFalse);
      expect(WeatherService.isValidGeo(double.nan, 104), isFalse);
      expect(WeatherService.isValidGeo(null, 104), isFalse);
      expect(WeatherService.isValidGeo(30, null), isFalse);
      expect(
        WeatherService.cacheKeyFor(query: 'Chengdu', label: '成都', region: '四川'),
        'Chengdu|成都|四川',
      );
      expect(
        WeatherService.cacheKeyFor(
          query: 'Chengdu',
          label: '成都',
          region: '四川',
          lat: 30.5728,
          lng: 104.0668,
        ),
        'gps:30.573,104.067|成都|四川',
      );
      // 坐标缺失时忽略坐标片段，与旧 key 一致。
      expect(
        WeatherService.cacheKeyFor(
          query: 'Chengdu',
          label: '成都',
          region: '四川',
          lat: null,
          lng: 104,
        ),
        'Chengdu|成都|四川',
      );
    });

    test(
      '优先请求服务端缓存：带 X-API-Key 头、密钥不进 URL；命中本地缓存不重复请求；force 带 refresh=1',
      () async {
        var calls = 0;
        Uri? lastUri;
        Map<String, String>? lastHeaders;
        WeatherService.instance.clearCache();
        WeatherService.debugConfigLoader = () async =>
            (baseUrl: 'https://lifeos.example.com/', apiKey: 'secret-key-123');
        WeatherService.debugServerJson = (uri, headers) async {
          calls++;
          lastUri = uri;
          lastHeaders = headers;
          return {
            'ok': true,
            'stale': false,
            'weather': {
              'city': '成都',
              'tempC': 21,
              'desc': '晴',
              'source': 'open-meteo',
            },
          };
        };
        WeatherService.debugDirectFetcher =
            ({
              required query,
              required label,
              required region,
              lat,
              lng,
            }) async {
              fail('服务端缓存成功时不应降级直连');
            };

        final w = await WeatherService.instance.fetch(
          query: 'Chengdu',
          label: '成都',
          region: '四川',
        );
        expect(w, isNotNull);
        expect(w!.tempC, 21.0);
        expect(w.fromServerCache, isTrue);
        expect(w.stale, isFalse);
        expect(w.source, 'open-meteo');
        expect(calls, 1);
        expect(lastUri!.path, '/api/weather');
        expect(lastUri!.queryParameters['city'], '成都');
        expect(lastUri!.queryParameters['province'], '四川');
        expect(lastUri!.queryParameters['refresh'], isNull);
        expect(
          lastUri.toString(),
          isNot(contains('secret-key-123')),
          reason: '密钥不得出现在 URL',
        );
        final lowerHeaders = {
          for (final e in lastHeaders!.entries) e.key.toLowerCase(): e.value,
        };
        expect(lowerHeaders['x-api-key'], 'secret-key-123');
        expect(lowerHeaders['accept'], 'application/json');

        // 10 分钟本地缓存：再次 fetch 不再请求服务端。
        final again = await WeatherService.instance.fetch(
          query: 'Chengdu',
          label: '成都',
          region: '四川',
        );
        expect(identical(again, w), isTrue);
        expect(calls, 1);
        expect(WeatherService.instance.cachedFor('Chengdu|成都|四川'), isNotNull);

        // 强制刷新：带 refresh=1 重新请求。
        final refreshed = await WeatherService.instance.fetch(
          query: 'Chengdu',
          label: '成都',
          region: '四川',
          force: true,
        );
        expect(refreshed, isNotNull);
        expect(calls, 2);
        expect(lastUri!.queryParameters['refresh'], '1');
        expect(WeatherService.cacheTtl, const Duration(minutes: 10));
      },
    );

    test('服务端失败（返回空/抛错/未配置）时降级旧直连；旧缓存不被失败覆盖；全部失败返回 null', () async {
      WeatherService.instance.clearCache();
      WeatherService.debugConfigLoader = () async =>
          (baseUrl: 'https://lifeos.example.com', apiKey: 'secret-key-123');
      var directCalls = 0;
      WeatherService.debugDirectFetcher =
          ({required query, required label, required region, lat, lng}) async {
            directCalls++;
            return WeatherNow(
              place: label,
              region: region,
              code: 0,
              condition: '晴',
              category: WeatherCategory.sun,
              tempC: 25,
              fetchedAt: DateTime.now(),
            );
          };

      // 服务端返回 null → 直连成功。
      WeatherService.debugServerJson = (uri, headers) async => null;
      final direct = await WeatherService.instance.fetch(
        query: 'Chengdu',
        label: '成都',
        region: '四川',
      );
      expect(direct, isNotNull);
      expect(direct!.fromServerCache, isFalse);
      expect(direct.tempC, 25.0);
      expect(direct.freshnessNote, isNot(contains('服务端缓存')));
      expect(directCalls, 1);

      // 服务端抛异常 → 直连成功（不同 key，避免命中缓存）。
      WeatherService.debugServerJson = (uri, headers) async =>
          throw Exception('boom');
      final fallback = await WeatherService.instance.fetch(
        query: 'Chongqing',
        label: '重庆',
        region: '重庆',
      );
      expect(fallback, isNotNull);
      expect(fallback!.fromServerCache, isFalse);
      expect(directCalls, 2);

      // 旧缓存不被失败覆盖：先成功缓存，再强制刷新但服务端与直连都失败 → 返回 null，旧缓存仍在。
      WeatherService.debugServerJson = (uri, headers) async => {
        'ok': true,
        'stale': false,
        'weather': {
          'city': '成都',
          'tempC': 19,
          'desc': '多云',
          'source': 'wttr.in',
        },
      };
      final good = await WeatherService.instance.fetch(
        query: 'Chengdu',
        label: '成都',
        region: '四川',
        force: true,
      );
      expect(good, isNotNull);
      expect(good!.tempC, 19.0);
      final cachedBefore = WeatherService.instance.cachedFor('Chengdu|成都|四川');
      expect(cachedBefore, isNotNull);

      WeatherService.debugServerJson = (uri, headers) async => null;
      WeatherService.debugDirectFetcher = ({
        required query,
        required label,
        required region,
        lat,
        lng,
      }) async => null;
      final failed = await WeatherService.instance.fetch(
        query: 'Chengdu',
        label: '成都',
        region: '四川',
        force: true,
      );
      expect(failed, isNull);
      final cachedAfter = WeatherService.instance.cachedFor('Chengdu|成都|四川');
      expect(cachedAfter, isNotNull, reason: '失败不应清除/覆盖旧缓存');
      expect(cachedAfter!.tempC, 19.0);
      expect(cachedAfter.fromServerCache, isTrue);
      final reuse = await WeatherService.instance.fetch(
        query: 'Chengdu',
        label: '成都',
        region: '四川',
      );
      expect(reuse!.tempC, 19.0);

      // 未配置服务器：不请求服务端，直接降级直连。
      WeatherService.debugConfigLoader = () async => null;
      var serverCalls = 0;
      WeatherService.debugServerJson = (uri, headers) async {
        serverCalls++;
        return null;
      };
      WeatherService.debugDirectFetcher =
          ({required query, required label, required region, lat, lng}) async =>
              WeatherNow(
                place: label,
                region: region,
                code: 0,
                condition: '晴',
                category: WeatherCategory.sun,
                tempC: 26,
                fetchedAt: DateTime.now(),
              );
      final noServer = await WeatherService.instance.fetch(
        query: 'Wuhan',
        label: '武汉',
        region: '湖北',
      );
      expect(noServer, isNotNull);
      expect(noServer!.fromServerCache, isFalse);
      expect(serverCalls, 0);

      // 清缓存后为空。
      WeatherService.instance.clearCache();
      expect(WeatherService.instance.cachedFor('Chengdu|成都|四川'), isNull);
    });
  });

  // =========================================================================
  // 6. 入口可达：行动页工具条 → 心愿价格追踪页
  // =========================================================================
  group('心愿与追价入口', () {
    testWidgets('行动页顶部只留筛选行 + 快捷工具菜单，唯一入口「心愿与追价」进入 WishlistPage', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);

      final state = AppState();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ActionPage(state: state)),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 旧的横向 6 个 ActionChip 与重复入口已移除：状态筛选行 + 紧凑快捷工具按钮。
      expect(find.byKey(const ValueKey('todo-filter-all')), findsOneWidget);
      expect(find.byKey(const ValueKey('todo-quick-tools')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('wishlist_price_tracking_entry')),
        findsNothing,
      );
      expect(find.textContaining('心愿单 ('), findsNothing);

      await tester.tap(find.byKey(const ValueKey('todo-quick-tools')));
      await tester.pumpAndSettle();
      final entry = find.byKey(const ValueKey('wishlist_entry'));
      expect(entry, findsOneWidget);
      expect(find.text('心愿与追价'), findsOneWidget);

      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(WishlistPage), findsOneWidget);
      // 未连接服务器时页面显示明确错误提示而不是崩溃/空白。
      expect(find.textContaining('尚未连接服务器'), findsWidgets);
    });
  });

  // =========================================================================
  // 7. v1.8.1 链接驱动追价（parse-link / product_url / image_url / 商品卡片）
  // =========================================================================
  group('v1.8.1 链接驱动追价', () {
    test('电商链接检测纯函数：常见平台链接/分享文案命中，普通文本不命中', () {
      expect(
        looksLikeEcommerceLinkText(
          '【淘宝】https://item.taobao.com/item.htm?id=1 复制打开',
        ),
        isTrue,
      );
      expect(
        looksLikeEcommerceLinkText('https://item.jd.com/100012043978.html'),
        isTrue,
      );
      expect(
        looksLikeEcommerceLinkText(
          '拼多多 https://mobile.yangkeduo.com/goods.html?goods_id=1',
        ),
        isTrue,
      );
      expect(looksLikeEcommerceLinkText('https://m.tb.cn/h.abc123'), isTrue);
      expect(looksLikeEcommerceLinkText('【京东】好物分享，复制本条消息打开京东'), isTrue);
      expect(looksLikeEcommerceLinkText('今天天气不错'), isFalse);
      expect(looksLikeEcommerceLinkText(''), isFalse);
      expect(looksLikeEcommerceLinkText('   '), isFalse);
      expect(
        extractFirstUrl('【淘宝】看看这个 https://item.taobao.com/item.htm?id=1，很好用'),
        'https://item.taobao.com/item.htm?id=1',
      );
      expect(extractFirstUrl('没有链接'), isNull);
    });

    test(
      'parseLink / createWishItem / updateItem：请求体与 product_url/image_url 透传',
      () async {
        final seen = <http.Request>[];
        final client = MockClient((req) async {
          seen.add(req);
          if (req.url.path == '/api/prices/parse-link') {
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            if (body['text'] == 'bad') {
              return _json({
                'error': 'invalid_text',
                'message': '没有识别到商品链接',
              }, status: 400);
            }
            return _json({
              'ok': true,
              'url': 'https://item.taobao.com/item.htm?id=123456',
              'platform': '淘宝',
              'title': '降噪蓝牙耳机',
              'price': 199.5,
              'image_url': 'https://img.example.com/a.jpg',
              'source': 'meta',
              'warnings': [],
            });
          }
          if (req.url.path == '/api/wishlist')
            return _json({'ok': true, 'id': 'wish_x'});
          if (req.method == 'PATCH')
            return _json({'item': _summary(history: [])});
          return _json({'error': 'not_found'}, status: 404);
        });
        final svc = _service(client);

        final parsed = await svc.parseLink(
          '  【淘宝】 https://item.taobao.com/item.htm?id=123456  ',
        );
        expect(parsed['ok'], isTrue);
        expect(parsed['platform'], '淘宝');
        expect(parsed['title'], '降噪蓝牙耳机');
        expect(parsed['price'], 199.5);
        expect(parsed['url'], 'https://item.taobao.com/item.htm?id=123456');
        expect(parsed['image_url'], 'https://img.example.com/a.jpg');
        expect(seen.last.method, 'POST');
        expect(seen.last.url.path, '/api/prices/parse-link');
        expect(seen.last.headers['X-API-Key'], 'test-key-123');
        final parseBody = jsonDecode(seen.last.body) as Map<String, dynamic>;
        expect(parseBody['text'], contains('item.taobao.com'));

        await expectLater(
          svc.parseLink('   '),
          throwsA(
            isA<PriceApiException>().having(
              (e) => e.statusCode,
              'statusCode',
              400,
            ),
          ),
        );
        await expectLater(
          svc.parseLink('bad'),
          throwsA(
            isA<PriceApiException>()
                .having((e) => e.statusCode, 'statusCode', 400)
                .having((e) => e.message, 'message', '没有识别到商品链接'),
          ),
        );

        final id = await svc.createWishItem(
          title: '降噪蓝牙耳机',
          platform: '淘宝',
          targetPrice: 159,
          productUrl: ' https://item.taobao.com/item.htm?id=123456 ',
          imageUrl: 'https://img.example.com/a.jpg',
        );
        expect(id, startsWith('wish_'));
        expect(seen.last.method, 'PUT');
        expect(seen.last.url.path, '/api/wishlist');
        final createBody = jsonDecode(seen.last.body) as Map<String, dynamic>;
        expect(
          createBody['product_url'],
          'https://item.taobao.com/item.htm?id=123456',
        );
        expect(createBody['image_url'], 'https://img.example.com/a.jpg');
        expect(createBody['platform'], '淘宝');
        expect(createBody['target_price'], 159);

        await svc.updateItem(
          'wish_1',
          productUrl: 'https://item.jd.com/1.html',
          imageUrl: 'https://img.example.com/b.jpg',
        );
        expect(seen.last.method, 'PATCH');
        expect(seen.last.url.path, '/api/prices/items/wish_1');
        final patchBody = jsonDecode(seen.last.body) as Map<String, dynamic>;
        expect(patchBody, {
          'product_url': 'https://item.jd.com/1.html',
          'image_url': 'https://img.example.com/b.jpg',
        });

        // 传空字符串表示清空（服务端按 null 处理）。
        await svc.updateItem('wish_1', productUrl: '', imageUrl: '  ');
        final clearBody = jsonDecode(seen.last.body) as Map<String, dynamic>;
        expect(clearBody.containsKey('product_url'), isTrue);
        expect(clearBody['product_url'], isNull);
        expect(clearBody['image_url'], isNull);
      },
    );

    testWidgets('PriceTrackerTile：平台徽标 + 打开商品页按钮（含旧数据地图兼容/点击不崩溃）', (
      tester,
    ) async {
      final item = <String, dynamic>{
        ..._summary(
          history: [_pt(_iso1, 219), _pt(_iso2, 209)],
          targetPrice: 199,
        ),
        'product_url': 'https://item.jd.com/100012043978.html',
      };
      await tester.pumpWidget(
        _wrap(SingleChildScrollView(child: PriceTrackerTile(item: item))),
      );
      expect(find.text('京东'), findsOneWidget);
      final openBtn = find.byKey(
        const ValueKey('wishlist-open-product-wish_1'),
      );
      expect(openBtn, findsOneWidget);
      expect(find.text('打开商品页'), findsOneWidget);
      await tester.tap(openBtn);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 无 product_url 的旧条目地图：不显示按钮、不崩溃。
      final legacy = _summary(id: 'wish_old', history: [_pt(_iso1, 99)]);
      await tester.pumpWidget(
        _wrap(
          SingleChildScrollView(
            child: PriceTrackerTile(
              key: const ValueKey('legacy'),
              item: legacy,
            ),
          ),
        ),
      );
      expect(find.text('打开商品页'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('WishlistPage：剪贴板提示 → 一键解析填充 → 创建携带 product_url → 卡片平台徽标/打开商品页', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);

      const shareText =
          '【淘宝】7\$3kX 降噪蓝牙耳机 https://item.taobao.com/item.htm?id=123456 复制打开淘宝';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.getData') {
              return <String, dynamic>{'text': shareText};
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      var items = <Map<String, dynamic>>[];
      final parseBodies = <Map<String, dynamic>>[];
      final wishlistBodies = <Map<String, dynamic>>[];
      final recordBodies = <Map<String, dynamic>>[];
      final client = MockClient((req) async {
        final path = req.url.path;
        if (req.method == 'GET' && path == '/api/prices/items') {
          return _json({
            'items': items,
            'unread_alerts': 0,
            'unread_by_item': {},
          });
        }
        if (req.method == 'GET' && path == '/api/prices/alerts') {
          return _json({'alerts': [], 'unread': 0});
        }
        if (req.method == 'POST' && path == '/api/prices/parse-link') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          parseBodies.add(body);
          if ((body['text'] ?? '').toString().contains('bad')) {
            return _json({
              'error': 'invalid_text',
              'message': '没有识别到商品链接',
            }, status: 400);
          }
          return _json({
            'ok': true,
            'url': 'https://item.taobao.com/item.htm?id=123456',
            'platform': '淘宝',
            'title': '降噪蓝牙耳机',
            'price': 199.5,
            'image_url': null,
            'source': 'text',
            'warnings': ['页面反爬，仅根据分享文案解析'],
          });
        }
        if (req.method == 'PUT' && path == '/api/wishlist') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          wishlistBodies.add(body);
          items = [
            <String, dynamic>{
              'id': body['id'],
              'title': body['title'],
              'platform': body['platform'],
              'product_url': body['product_url'],
              'image_url': body['image_url'],
              'barcode': body['barcode'],
              'status': 'watching',
              'current_price': null,
              'target_price': body['target_price'],
              'stats': <String, dynamic>{
                'current': null,
                'lowest': null,
                'count': 0,
                'target_price': body['target_price'],
                'at_target': false,
                'gap_to_target': null,
                'latest_source': 'manual',
                'history': <dynamic>[],
              },
            },
          ];
          return _json({'ok': true, 'id': body['id']});
        }
        if (req.method == 'POST' && path == '/api/prices/record') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          recordBodies.add(body);
          final created = items.single;
          final hist = [
            _pt(
              _iso3,
              body['price'] as num,
              source: (body['source'] ?? 'manual').toString(),
              note: body['note'] as String?,
            ),
          ];
          items = [
            <String, dynamic>{
              ...created,
              'current_price': body['price'],
              'stats': <String, dynamic>{
                'current': body['price'],
                'lowest': body['price'],
                'count': 1,
                'target_price': created['target_price'],
                'at_target': false,
                'gap_to_target': null,
                'latest_source': (body['source'] ?? 'manual').toString(),
                'history': hist,
              },
            },
          ];
          return _json({
            'ok': true,
            'at_target': false,
            'alert_created': false,
            'history': hist,
          }, status: 201);
        }
        return _json({'error': 'not_found'}, status: 404);
      });
      final svc = _service(client);

      await tester.pumpWidget(MaterialApp(home: WishlistPage(service: svc)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 空列表 → 打开新建心愿弹窗。
      await tester.tap(find.byTooltip('新建心愿'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('wishlist-link-input')), findsOneWidget);
      expect(find.byKey(const ValueKey('wishlist-parse-link')), findsOneWidget);

      // 剪贴板含电商链接：仅提示，不静默覆盖输入。
      final clipChip = find.byKey(const ValueKey('wishlist-clipboard-fill'));
      expect(clipChip, findsOneWidget);
      final linkField = find.byKey(const ValueKey('wishlist-link-input'));
      expect(tester.widget<TextField>(linkField).controller!.text, isEmpty);

      // 解析失败：内联错误提示，对话框保持打开。
      await tester.enterText(linkField, 'bad link');
      await tester.tap(find.byKey(const ValueKey('wishlist-parse-link')));
      await tester.pumpAndSettle();
      expect(find.text('解析失败：没有识别到商品链接'), findsOneWidget);
      expect(find.byKey(const ValueKey('wishlist-link-input')), findsOneWidget);

      // 点击剪贴板提示填入分享文案。
      await tester.tap(clipChip);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(linkField).controller!.text, shareText);

      // 一键解析：填充标题/平台/当前价/商品链接，并展示警告。
      await tester.tap(find.byKey(const ValueKey('wishlist-parse-link')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('new-wish-title')))
            .controller!
            .text,
        '降噪蓝牙耳机',
      );
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('new-wish-current')))
            .controller!
            .text,
        '199.50',
      );
      expect(find.text('解析价格 ¥199.50'), findsOneWidget);
      expect(find.textContaining('页面反爬'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('new-wish-platform')),
          matching: find.text('淘宝'),
        ),
        findsOneWidget,
      );
      expect(parseBodies, hasLength(2));
      expect(parseBodies.last['text'], shareText);

      // 填目标价并保存。
      await tester.enterText(find.byKey(const Key('new-wish-target')), '159');
      await tester.tap(find.byKey(const Key('new-wish-save')));
      await tester.pumpAndSettle();

      expect(wishlistBodies, hasLength(1));
      final created = wishlistBodies.single;
      expect(created['title'], '降噪蓝牙耳机');
      expect(created['platform'], '淘宝');
      expect(
        created['product_url'],
        'https://item.taobao.com/item.htm?id=123456',
      );
      expect(
        created.containsKey('image_url'),
        isFalse,
        reason: '解析未返回封面图时不发送 image_url',
      );
      expect(created['target_price'], 159);
      expect(recordBodies, hasLength(1));
      expect(recordBodies.single['price'], 199.5);
      expect(recordBodies.single['source'], 'manual');

      // 卡片：平台徽标 + 打开商品页按钮 + 价格。
      expect(find.text('降噪蓝牙耳机'), findsOneWidget);
      expect(find.text('淘宝'), findsOneWidget);
      expect(find.text('¥199.50'), findsOneWidget);
      final openBtn = find.byKey(
        ValueKey('wishlist-open-product-${created['id']}'),
      );
      expect(openBtn, findsOneWidget);
      await tester.tap(openBtn);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
