// v2.3 §10.2 S1–S4：来源注册表服务与来源管理页（列表/新增/试抓/启停/导入/只读/404/垂类/核验/授权导入）。
import 'dart:convert';

// 与项目其余测试保持一致使用 flutter/material。
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/settings/sources_management_page.dart';
import 'package:lifeos_app/services/source_registry_service.dart';

http.Response _json(int status, Map<String, dynamic> body) =>
    http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );

Map<String, dynamic> _source({
  required String id,
  String kind = 'rss',
  String name = '',
  String? url,
  int enabled = 1,
  int priority = 0,
  int refreshIntervalMin = 60,
  int cacheTtlMin = 30,
  int requiresAuth = 0,
  String? category,
  String? lastFetchAt = '2026-12-21T03:00:00.000Z',
  String? lastStatus = 'ok',
  String? lastError,
  int consecutiveFailures = 0,
  int lastItemCount = 3,
  String? expireAt,
  bool expired = false,
  String? costNote,
}) => <String, dynamic>{
  'id': id,
  'kind': kind,
  'name': name.isEmpty ? id : name,
  'url': url ?? 'https://example.com/$id.xml',
  'category': category,
  'enabled': enabled,
  'priority': priority,
  'refresh_interval_min': refreshIntervalMin,
  'last_fetch_at': lastFetchAt,
  'last_status': lastStatus,
  'last_error': lastError,
  'cache_ttl_min': cacheTtlMin,
  'requires_auth': requiresAuth,
  'cost_note': costNote,
  'expire_at': expireAt,
  'config': const <String, dynamic>{},
  'last_item_count': lastItemCount,
  'last_good_at': lastFetchAt,
  'consecutive_failures': consecutiveFailures,
  'created_by': 'admin',
  'created_at': '2026-12-01T00:00:00.000Z',
  'updated_at': '2026-12-21T00:00:00.000Z',
  'deleted_at': null,
  'expired': expired,
};

Map<String, dynamic> _verticalWeather() => <String, dynamic>{
  'id': 'weather',
  'name': '天气',
  'category': 'weather',
  'provider': 'Open-Meteo（首选）+ wttr.in（降级）',
  'module': 'src/lib/briefing-sources.ts',
  'authorization': 'public',
  'cost_note': '免费公网接口；无 Key',
  'refresh_interval_min': 30,
  'cache_ttl_min': 20,
  'expire_policy': '数值预报含生成时刻 fetched_at/valid_at',
  'configured': true,
  'verified': true,
  'verification_status': 'verified',
  'status': 'degraded_capable',
  'note': '已接入现有天气模块；降级时界面必须标注 degraded',
};

Map<String, dynamic> _verticalExpress() => <String, dynamic>{
  'id': 'express',
  'name': '快递',
  'category': 'express',
  'provider': '手动登记 / 面单识别导入（packages）',
  'module': 'src/lib/recognize.ts',
  'authorization': 'manual',
  'cost_note': '未配置授权物流查询 API：不编造接口，仅手动/识别导入',
  'refresh_interval_min': 0,
  'cache_ttl_min': 0,
  'expire_policy': '手动登记时间即记录时间；无自动刷新',
  'configured': false,
  'verified': false,
  'verification_status': 'manual_only',
  'status': 'manual_only',
  'note': '可通过截图识别或授权导入登记包裹；未授权查询源时显示手工记录时间',
};

Map<String, dynamic> _integrationsFixture() => <String, dynamic>{
  'integrations': <Map<String, dynamic>>[
    {
      'provider': 'miniflux',
      'configured': true,
      'enabled': true,
      'note': 'Env: MINIFLUX_URL + MINIFLUX_API_TOKEN',
    },
    {
      'provider': 'freshrss',
      'configured': false,
      'enabled': true,
      'note': 'Env: FRESHRSS_URL + FRESHRSS_API_TOKEN',
    },
    {
      'provider': 'folo',
      'configured': false,
      'enabled': false,
      'note': 'Folo 暂无公开稳定的第三方 API，当前保持禁用占位',
    },
  ],
};

Map<String, dynamic> _briefingFixture() => <String, dynamic>{
  'today': '2026-12-21',
  'is_today': true,
  'is_shared': false,
  'briefing': <String, dynamic>{
    'ai_deals': <Map<String, dynamic>>[
      {
        'title': 'AI 额度已核实',
        'summary': '可信源条目',
        'url': 'https://ai.example/1',
        'source': 'AIHOT',
        'published_at': '2026-12-20T00:00:00.000Z',
        'claim_status': 'verified',
        'claimable': true,
        'region': 'CN',
        'expires_at': '2026-12-31',
        'verification_reason': 'ok',
      },
      {
        'title': 'AI 资讯未核实',
        'summary': '标题筛选候选',
        'url': 'https://ai.example/2',
        'source': '标题筛选',
        'claim_status': 'unverified',
        'claimable': false,
        'verification_reason': 'untrusted_source',
      },
      {
        'title': '过期活动',
        'summary': '已过期',
        'url': 'https://ai.example/3',
        'source': 'AIHOT',
        'claim_status': 'expired',
        'claimable': false,
        'expires_at': '2026-12-01',
      },
    ],
    'news_summary': <Map<String, dynamic>>[
      {
        'title': '综合热点未标注',
        'summary': '热点摘要',
        'tag': '新闻',
        'url': 'https://news.example/x',
      },
    ],
  },
};

class _Server {
  _Server({bool withData = true}) {
    if (withData) {
      adminSources.addAll(<Map<String, dynamic>>[
        _source(
          id: 'rss1',
          name: '官方公告',
          kind: 'rss',
          url: 'https://example.com/feed.xml',
          priority: 10,
          category: 'news',
          costNote: '免费',
        ),
        _source(
          id: 'rss-disabled',
          name: '失败订阅',
          kind: 'rss',
          url: 'https://example.com/bad.xml',
          enabled: 0,
          priority: 0,
          lastStatus: 'failed',
          lastError: 'timeout',
          consecutiveFailures: 2,
          requiresAuth: 1,
          expireAt: '2026-01-01',
          expired: true,
        ),
        _source(
          id: 'searxng1',
          name: '自建 SearXNG',
          kind: 'searxng',
          url: 'https://search.example.com',
          priority: 5,
        ),
      ]);
      memberSources.addAll(<Map<String, dynamic>>[
        _source(
          id: 'rss1',
          name: '官方公告',
          kind: 'rss',
          url: 'https://example.com/feed.xml',
          priority: 10,
          category: 'news',
          costNote: '免费',
        ),
      ]);
      vertical.addAll(<Map<String, dynamic>>[
        _verticalWeather(),
        _verticalExpress(),
      ]);
      integrations.addAll(
        (_integrationsFixture()['integrations'] as List)
            .cast<Map<String, dynamic>>(),
      );
    }
  }

  final List<http.Request> requests = <http.Request>[];
  final List<Map<String, dynamic>> adminSources = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> memberSources = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> vertical = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> integrations = <Map<String, dynamic>>[];
  Map<String, dynamic>? briefing =
      _briefingFixture()['briefing'] as Map<String, dynamic>?;
  bool adminForbidden = false;
  bool allNotFound = false;

  MockClient get client => MockClient((request) async {
    requests.add(request);
    if (allNotFound) {
      return _json(404, <String, dynamic>{
        'error': 'not_found',
        'message': '接口不存在',
      });
    }
    final method = request.method;
    final path = request.url.path;
    Map<String, dynamic> body = <String, dynamic>{};
    if (request.body.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(request.body);
        if (decoded is Map) {
          body = decoded.map((k, v) => MapEntry(k.toString(), v));
        }
      } catch (_) {
        body = <String, dynamic>{};
      }
    }

    if (method == 'GET' && path == '/api/admin/sources') {
      if (adminForbidden) {
        return _json(403, <String, dynamic>{
          'error': 'forbidden',
          'message': '需要管理员权限',
        });
      }
      return _json(200, <String, dynamic>{
        'sources': adminSources,
        'integrations': integrations,
      });
    }
    if (method == 'GET' && path == '/api/sources') {
      return _json(200, <String, dynamic>{
        'sources': memberSources,
        'vertical': vertical,
        'integrations': integrations,
      });
    }
    if (method == 'GET' && path == '/api/sources/vertical') {
      return _json(200, <String, dynamic>{'sources': vertical});
    }
    if (method == 'GET' && path == '/api/admin/sources/integrations') {
      return _json(200, <String, dynamic>{'integrations': integrations});
    }
    if (method == 'GET' && path == '/api/briefings/today') {
      return _json(200, <String, dynamic>{
        'today': '2026-12-21',
        'is_today': true,
        'is_shared': false,
        'briefing': briefing,
      });
    }
    if (method == 'POST' && path == '/api/admin/sources') {
      if ((body['name'] ?? '').toString() == '重复') {
        return _json(409, <String, dynamic>{
          'error': 'duplicate_source',
          'message': '相同 URL 的来源已存在',
          'existing_id': 'x',
        });
      }
      final created = _source(
        id: 'new-${adminSources.length + 1}',
        kind: (body['kind'] ?? 'rss').toString(),
        name: (body['name'] ?? '').toString(),
        url: (body['url'] ?? 'https://example.com/new.xml').toString(),
        enabled: body['enabled'] == false ? 0 : 1,
        priority: body['priority'] is num ? (body['priority'] as num).toInt() : 0,
        requiresAuth: body['requires_auth'] == true ? 1 : 0,
        category: body['category']?.toString(),
        costNote: body['cost_note']?.toString(),
        expireAt: body['expire_at']?.toString(),
        lastFetchAt: null,
        lastStatus: null,
        lastItemCount: 0,
      );
      adminSources.add(created);
      memberSources.add(created);
      return _json(201, <String, dynamic>{'source': created});
    }
    if (method == 'POST' && path == '/api/admin/sources/import') {
      final dry = body['dry_run'] == true;
      return _json(200, <String, dynamic>{
        'preview': dry,
        'total': 4,
        'imported': dry
            ? const <Map<String, dynamic>>[]
            : <Map<String, dynamic>>[
                _source(id: 'imp1', name: '导入源一'),
                _source(id: 'imp2', name: '导入源二'),
              ],
        'would_import': dry
            ? <Map<String, dynamic>>[
                {
                  'name': '导入源一',
                  'url': 'https://a.example/feed',
                  'kind': body['default_kind'] ?? 'rss',
                },
                {
                  'name': '导入源二',
                  'url': 'https://b.example/feed',
                  'kind': body['default_kind'] ?? 'rss',
                },
              ]
            : const <Map<String, dynamic>>[],
        'duplicates': <Map<String, dynamic>>[
          {
            'name': '已有源',
            'url': 'https://dup.example/feed',
            'reason': 'already_exists',
          },
        ],
        'errors': <Map<String, dynamic>>[
          {
            'name': '坏源',
            'url': 'ftp://bad',
            'error': 'invalid_url',
          },
        ],
      });
    }
    final verticalTest = RegExp(
      r'^/api/admin/sources/vertical/([^/]+)/test$',
    ).firstMatch(path);
    if (method == 'POST' && verticalTest != null) {
      return _json(200, <String, dynamic>{
        'id': verticalTest.group(1),
        'ok': false,
        'skipped': true,
        'status': 'manual_only',
        'verification_status': 'manual_only',
        'items': const <Map<String, String>>[],
        'note': '未配置来源：仅手动记录',
        'fetched_at': '2026-12-21T00:00:00.000Z',
      });
    }
    final testMatch = RegExp(r'^/api/admin/sources/([^/]+)/test$').firstMatch(
      path,
    );
    if (method == 'POST' && testMatch != null) {
      final id = testMatch.group(1)!;
      final src = adminSources.firstWhere(
        (s) => s['id'] == id,
        orElse: () => adminSources.first,
      );
      return _json(200, <String, dynamic>{
        'source_id': id,
        'source_name': src['name'],
        'ok': true,
        'skipped': false,
        'status': 'ok',
        'items': <Map<String, dynamic>>[
          {'title': '样例条目一', 'link': 'https://example.com/1'},
          {'title': '样例条目二'},
        ],
        'sample': <Map<String, dynamic>>[
          {'title': '样例条目一'},
        ],
        'stale': false,
        'from_cache': false,
        'cached_at': null,
        'elapsed_ms': 42,
        'fetched_at': '2026-12-21T00:00:00.000Z',
        'source': src,
      });
    }
    final enableMatch = RegExp(
      r'^/api/admin/sources/([^/]+)/(enable|disable)$',
    ).firstMatch(path);
    if (method == 'POST' && enableMatch != null) {
      final id = enableMatch.group(1)!;
      final enable = enableMatch.group(2) == 'enable';
      final src = adminSources.firstWhere((s) => s['id'] == id);
      src['enabled'] = enable ? 1 : 0;
      return _json(200, <String, dynamic>{'source': src});
    }
    final idMatch = RegExp(r'^/api/admin/sources/([^/]+)$').firstMatch(path);
    if (idMatch != null) {
      final id = idMatch.group(1)!;
      if (method == 'PUT') {
        final src = adminSources.firstWhere((s) => s['id'] == id);
        src.addAll(body);
        return _json(200, <String, dynamic>{'source': src});
      }
      if (method == 'DELETE') {
        adminSources.removeWhere((s) => s['id'] == id);
        memberSources.removeWhere((s) => s['id'] == id);
        return _json(200, <String, dynamic>{'ok': true, 'id': id});
      }
    }
    if (method == 'POST' && path == '/api/import/authorized') {
      if (body['confirm'] == true) {
        return _json(200, <String, dynamic>{
          'applied': true,
          'preview': false,
          'source': body['source'] ?? 'text',
          'kind': body['kind'] ?? 'auto',
          'items': <Map<String, dynamic>>[
            {
              'kind': 'train_ticket',
              'target': 'trips',
              'preview_text': 'G1234 北京→上海 2026-12-25',
              'fields': const <String, dynamic>{},
              'dedupe_key': 'k',
              'duplicate': false,
              'status': 'created',
              'id': 'trip-1',
            },
          ],
          'warnings': const <String>[],
          'created': 1,
          'duplicates': 0,
          'errors': const <Map<String, dynamic>>[],
        });
      }
      return _json(200, <String, dynamic>{
        'preview': true,
        'applied': false,
        'source': body['source'] ?? 'text',
        'kind': body['kind'] ?? 'auto',
        'items': <Map<String, dynamic>>[
          {
            'kind': 'train_ticket',
            'target': 'trips',
            'preview_text': 'G1234 北京→上海 2026-12-25',
            'verified_status': 'verified',
            'fields': const <String, dynamic>{},
            'dedupe_key': 'k',
            'duplicate': false,
            'existing_id': null,
          },
        ],
        'warnings': <String>['截图来源仅作为来源标记'],
      });
    }
    return _json(404, <String, dynamic>{'error': 'not_found'});
  });

  SourceRegistryService service() => SourceRegistryService(
    baseUrl: 'http://sources.test/',
    apiKey: 'test-api-key',
    httpClient: client,
  );
}

Future<_Server> _pumpPage(
  WidgetTester tester, {
  bool isAdmin = true,
  _Server? server,
}) async {
  tester.view.physicalSize = const Size(900, 20000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final s = server ?? _Server();
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: SourcesManagementPage(service: s.service(), isAdmin: isAdmin),
    ),
  );
  await tester.pump();
  await tester.pumpAndSettle();
  return s;
}

dynamic _jsonBody(http.Request r) => jsonDecode(r.body);

void main() {
  group('SourceRegistryService', () {
    test('REST 路径/方法与解析：成员/管理员列表、CRUD、启停、试抓、导入、授权导入、简报', () async {
      final server = _Server();
      final service = server.service();

      final adminSnap = await service.fetchAdminSources(includeDisabled: true);
      expect(adminSnap.sources.length, 3);
      expect(adminSnap.fromAdminApi, isTrue);
      expect(adminSnap.integrations.length, 3);
      final adminReq = server.requests.last;
      expect(adminReq.method, 'GET');
      expect(adminReq.url.path, '/api/admin/sources');
      expect(adminReq.url.queryParameters['include_disabled'], '1');
      final disabled = adminSnap.sources.firstWhere((s) => s.id == 'rss-disabled');
      expect(disabled.enabled, isFalse);
      expect(disabled.requiresAuth, isTrue);
      expect(disabled.expired, isTrue);
      expect(disabled.isFailed, isTrue);
      expect(disabled.consecutiveFailures, 2);
      expect(disabled.lastError, 'timeout');

      final memberSnap = await service.fetchMemberSources();
      expect(server.requests.last.url.path, '/api/sources');
      expect(memberSnap.sources.single.name, '官方公告');
      expect(memberSnap.vertical.length, 2);
      expect(memberSnap.vertical.map((v) => v.id), containsAll(<String>['weather', 'express']));
      expect(memberSnap.vertical.last.manualOnly, isTrue);

      final verticalOnly = await service.fetchVerticalSources();
      expect(server.requests.last.url.path, '/api/sources/vertical');
      expect(verticalOnly.length, 2);

      final created = await service.createSource(
        const SourceDraft(
          kind: 'rss',
          name: '新订阅',
          url: 'https://new.example/feed.xml',
          category: 'tech',
          priority: 7,
          refreshIntervalMin: 45,
          cacheTtlMin: 15,
          requiresAuth: true,
          costNote: '免费',
          expireAt: '2026-12-31',
        ),
      );
      final createReq = server.requests.last;
      expect(createReq.method, 'POST');
      expect(createReq.url.path, '/api/admin/sources');
      final createBody = _jsonBody(createReq) as Map<String, dynamic>;
      expect(createBody['kind'], 'rss');
      expect(createBody['name'], '新订阅');
      expect(createBody['url'], 'https://new.example/feed.xml');
      expect(createBody['category'], 'tech');
      expect(createBody['enabled'], isTrue);
      expect(createBody['priority'], 7);
      expect(createBody['refresh_interval_min'], 45);
      expect(createBody['cache_ttl_min'], 15);
      expect(createBody['requires_auth'], isTrue);
      expect(createBody['cost_note'], '免费');
      expect(createBody['expire_at'], '2026-12-31');
      expect(created.name, '新订阅');
      expect(created.id, startsWith('new-'));

      final updated = await service.updateSource('rss1', <String, dynamic>{
        'priority': 99,
      });
      final putReq = server.requests.last;
      expect(putReq.method, 'PUT');
      expect(putReq.url.path, '/api/admin/sources/rss1');
      expect((_jsonBody(putReq) as Map<String, dynamic>)['priority'], 99);
      expect(updated.priority, 99);

      final disabledEntry = await service.setSourceEnabled('rss1', false);
      expect(server.requests.last.method, 'POST');
      expect(server.requests.last.url.path, '/api/admin/sources/rss1/disable');
      expect(disabledEntry.enabled, isFalse);
      final enabledEntry = await service.setSourceEnabled('rss1', true);
      expect(server.requests.last.url.path, '/api/admin/sources/rss1/enable');
      expect(enabledEntry.enabled, isTrue);

      final testResult = await service.testSource('rss1', timeoutMs: 1500);
      final testReq = server.requests.last;
      expect(testReq.method, 'POST');
      expect(testReq.url.path, '/api/admin/sources/rss1/test');
      expect((_jsonBody(testReq) as Map<String, dynamic>)['timeout_ms'], 1500);
      expect(testResult.ok, isTrue);
      expect(testResult.status, 'ok');
      expect(testResult.items.length, 2);
      expect(testResult.sample.single.title, '样例条目一');
      expect(testResult.elapsedMs, 42);
      expect(testResult.source?.id, 'rss1');

      final previewImport = await service.importSources(
        opml: '<opml><body><outline xmlUrl="https://a.example/feed"/></body></opml>',
        dryRun: true,
        defaultKind: 'rsshub',
      );
      final importReq = server.requests.last;
      expect(importReq.method, 'POST');
      expect(importReq.url.path, '/api/admin/sources/import');
      final importBody = _jsonBody(importReq) as Map<String, dynamic>;
      expect(importBody['opml'], contains('<outline'));
      expect(importBody['dry_run'], isTrue);
      expect(importBody['default_kind'], 'rsshub');
      expect(previewImport.preview, isTrue);
      expect(previewImport.wouldImport.length, 2);
      expect(previewImport.duplicates.single.reason, 'already_exists');
      expect(previewImport.errors.single.error, 'invalid_url');
      expect(previewImport.acceptedCount, 2);
      expect(previewImport.skippedCount, 1);
      expect(previewImport.errorCount, 1);

      final jsonImport = await service.importSources(
        sources: <Map<String, dynamic>>[
          <String, dynamic>{'name': 'J', 'url': 'https://j.example/feed'},
        ],
      );
      expect(jsonImport.imported.length, 2);
      expect(jsonImport.preview, isFalse);
      final jsonBody = _jsonBody(server.requests.last) as Map<String, dynamic>;
      expect(jsonBody['sources'], isA<List<dynamic>>());
      expect(jsonBody['dry_run'], isFalse);

      await service.deleteSource('searxng1');
      expect(server.requests.last.method, 'DELETE');
      expect(server.requests.last.url.path, '/api/admin/sources/searxng1');

      final vtest = await service.testVerticalSource('express');
      expect(server.requests.last.method, 'POST');
      expect(
        server.requests.last.url.path,
        '/api/admin/sources/vertical/express/test',
      );
      expect(vtest.ok, isFalse);
      expect(vtest.skipped, isTrue);
      expect(vtest.status, 'manual_only');

      final previewAuth = await service.previewAuthorizedImport(
        text: 'G1234 北京→上海 2026-12-25',
      );
      final authReq = server.requests.last;
      expect(authReq.method, 'POST');
      expect(authReq.url.path, '/api/import/authorized');
      final authBody = _jsonBody(authReq) as Map<String, dynamic>;
      expect(authBody['kind'], 'auto');
      expect(authBody['source'], 'text');
      expect(authBody['preview'], isTrue);
      expect(authBody['text'], contains('G1234'));
      expect(previewAuth.preview, isTrue);
      expect(previewAuth.items.single.target, 'trips');
      expect(previewAuth.items.single.verified, isTrue);
      expect(previewAuth.warnings, contains('截图来源仅作为来源标记'));

      final confirmAuth = await service.confirmAuthorizedImport(
        text: 'G1234 北京→上海 2026-12-25',
        kind: 'train_ticket',
        source: 'email',
        items: previewAuth.rawItems,
      );
      final confirmBody =
          _jsonBody(server.requests.last) as Map<String, dynamic>;
      expect(confirmBody['confirm'], isTrue);
      expect(confirmBody['kind'], 'train_ticket');
      expect(confirmBody['source'], 'email');
      expect(confirmBody['items'], isA<List<dynamic>>());
      expect(confirmAuth.applied, isTrue);
      expect(confirmAuth.created, 1);
      expect(confirmAuth.items.single.status, 'created');

      final feed = await service.fetchTodayBriefing();
      expect(server.requests.last.url.path, '/api/briefings/today');
      expect(feed.hasBriefing, isTrue);
      expect(feed.items.length, 4);
      final verified = feed.items[0];
      expect(verified.claimStatus, 'verified');
      expect(verified.showClaimable, isTrue);
      expect(verified.region, 'CN');
      final unverified = feed.items[1];
      expect(unverified.claimStatus, 'unverified');
      expect(unverified.showClaimable, isFalse);
      final expired = feed.items[2];
      expect(expired.claimStatus, 'expired');
      expect(expired.showClaimable, isFalse);
      final news = feed.items[3];
      expect(news.claimStatus, 'unverified');
      expect(news.showClaimable, isFalse);
      expect(news.fromAiDeals, isFalse);
    });

    test('简报 claimable 仅在 verified + claimable=true 时为 true', () {
      final feed = BriefingVerificationFeed.fromJson(<String, dynamic>{
        'today': '2026-12-21',
        'briefing': <String, dynamic>{
          'ai_deals': <Map<String, dynamic>>[
            {
              'title': 'a',
              'claim_status': 'verified',
              'claimable': false,
            },
            {
              'title': 'b',
              'claim_status': 'unverified',
              'claimable': true,
            },
            {'title': 'c'},
          ],
        },
      });
      expect(feed.items[0].showClaimable, isFalse);
      expect(feed.items[1].showClaimable, isFalse);
      expect(feed.items[2].claimStatus, 'unverified');
      expect(feed.items[2].showClaimable, isFalse);
    });
  });

  group('SourcesManagementPage', () {
    testWidgets('管理员：按类型分组展示状态/失败/过期/需授权与垂类、集成、核验和授权导入区块', (
      tester,
    ) async {
      final server = await _pumpPage(tester);
      expect(
        server.requests.any((r) => r.url.path == '/api/admin/sources'),
        isTrue,
      );
      expect(find.byKey(const ValueKey('sources-list')), findsOneWidget);
      expect(find.byKey(const ValueKey('sources-admin-note')), findsOneWidget);
      expect(find.text('信息源（3）'), findsOneWidget);
      expect(find.textContaining('RSS 订阅（2）'), findsOneWidget);
      expect(find.textContaining('SearXNG 搜索（1）'), findsOneWidget);
      expect(find.text('官方公告'), findsOneWidget);
      expect(find.text('失败订阅'), findsOneWidget);
      expect(find.text('自建 SearXNG'), findsOneWidget);
      expect(find.byKey(const ValueKey('source-card-rss-disabled')), findsOneWidget);
      expect(find.text('停用'), findsWidgets);
      final disabledCard = find.byKey(const ValueKey('source-card-rss-disabled'));
      expect(find.descendant(of: disabledCard, matching: find.text('已过期')), findsOneWidget);
      expect(find.descendant(of: disabledCard, matching: find.text('需授权')), findsOneWidget);
      expect(find.descendant(of: disabledCard, matching: find.text('抓取失败')), findsOneWidget);
      expect(find.textContaining('连续失败：2 次'), findsOneWidget);
      expect(find.byKey(const ValueKey('source-error-rss-disabled')), findsOneWidget);
      expect(find.textContaining('错误：timeout'), findsOneWidget);

      // 垂类适配器：天气已核实；快递未授权仅手工记录。
      expect(find.byKey(const ValueKey('vertical-card-weather')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('vertical-verification-weather')),
          matching: find.text('已核实'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('vertical-verification-express')),
          matching: find.text('未授权 · 仅手工记录'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('未授权来源不提供自动抓取'), findsOneWidget);

      // 集成状态与说明。
      expect(find.byKey(const ValueKey('integration-card-miniflux')), findsOneWidget);
      expect(find.byKey(const ValueKey('integration-card-freshrss')), findsOneWidget);
      expect(find.byKey(const ValueKey('integration-card-folo')), findsOneWidget);
      expect(find.text('Miniflux'), findsOneWidget);
      expect(find.text('FreshRSS'), findsOneWidget);
      expect(find.text('Folo'), findsOneWidget);
      expect(find.byKey(const ValueKey('integrations-note')), findsOneWidget);
      expect(find.textContaining('客户端不上传或保存令牌'), findsOneWidget);

      // 资讯与来源核验：只有已核实且 claimable 的条目显示可领取。
      expect(find.text('资讯与来源核验（今日简报）'), findsOneWidget);
      expect(find.text('AI 额度已核实'), findsOneWidget);
      expect(find.text('AI 资讯未核实'), findsOneWidget);
      expect(find.text('过期活动'), findsOneWidget);
      expect(find.text('综合热点未标注'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('briefing-news-status-0')),
          matching: find.text('已核实'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('briefing-news-status-1')),
          matching: find.text('未核实'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('briefing-news-status-2')),
          matching: find.text('已过期'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('briefing-news-status-3')),
          matching: find.text('未核实'),
        ),
        findsOneWidget,
      );
      expect(find.text('可领取'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('briefing-news-claimable-0')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('briefing-news-claimable-1')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('briefing-news-claimable-2')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('briefing-news-claimable-3')),
        findsNothing,
      );

      // 授权导入区块入口存在。
      expect(find.byKey(const ValueKey('authorized-import-open')), findsOneWidget);
      expect(find.byKey(const ValueKey('authorized-import-card')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('筛选仅看失败/停用/过期', (tester) async {
      await _pumpPage(tester);
      expect(find.byKey(const ValueKey('source-card-rss1')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('sources-filter-failed')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-card-rss1')), findsNothing);
      expect(find.byKey(const ValueKey('source-card-rss-disabled')), findsOneWidget);
      expect(find.byKey(const ValueKey('source-card-searxng1')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('sources-kind-filter-rss')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-card-rss-disabled')), findsOneWidget);
      expect(find.byKey(const ValueKey('source-card-searxng1')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('新增来源：校验必填并提交 POST，保存不自动联网试抓', (tester) async {
      final server = await _pumpPage(tester);
      final before = server.requests
          .where((r) => r.method == 'POST' && r.url.path == '/api/admin/sources')
          .length;
      await tester.tap(find.byKey(const ValueKey('sources-add')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-editor-dialog')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('source-form-save')));
      await tester.pumpAndSettle();
      expect(find.text('请填写来源名称'), findsOneWidget);
      expect(
        server.requests
            .where((r) => r.method == 'POST' && r.url.path == '/api/admin/sources')
            .length,
        before,
      );

      await tester.enterText(
        find.byKey(const ValueKey('source-form-name')),
        '新订阅源',
      );
      await tester.enterText(
        find.byKey(const ValueKey('source-form-url')),
        'https://new.example/feed.xml',
      );
      await tester.enterText(
        find.byKey(const ValueKey('source-form-priority')),
        '20',
      );
      await tester.enterText(
        find.byKey(const ValueKey('source-form-expire')),
        '2026/12/31',
      );
      await tester.tap(find.byKey(const ValueKey('source-form-save')));
      await tester.pumpAndSettle();
      expect(find.text('到期日期格式需为 YYYY-MM-DD'), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('source-form-expire')),
        '2026-12-31',
      );
      await tester.tap(find.byKey(const ValueKey('source-form-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-editor-dialog')), findsNothing);

      final createReqs = server.requests
          .where(
            (r) => r.method == 'POST' && r.url.path == '/api/admin/sources',
          )
          .toList();
      expect(createReqs.length, before + 1);
      final body = _jsonBody(createReqs.last) as Map<String, dynamic>;
      expect(body['kind'], 'rss');
      expect(body['name'], '新订阅源');
      expect(body['url'], 'https://new.example/feed.xml');
      expect(body['priority'], 20);
      expect(body['expire_at'], '2026-12-31');
      expect(body['enabled'], isTrue);
      // 保存后不会自动调用 /test。
      expect(
        server.requests.any((r) => r.url.path == '/api/admin/sources/new-4/test'),
        isFalse,
      );
      expect(find.text('新订阅源'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('试抓结果展示摘要，随后可关闭', (tester) async {
      final server = await _pumpPage(tester);
      await tester.tap(find.byKey(const ValueKey('source-test-rss1')));
      await tester.pumpAndSettle();

      final req = server.requests.lastWhere(
        (r) => r.url.path == '/api/admin/sources/rss1/test',
      );
      expect(req.method, 'POST');
      expect(find.byKey(const ValueKey('source-test-result-dialog')), findsOneWidget);
      expect(find.textContaining('试抓成功'), findsWidgets);
      expect(find.textContaining('条目：2 条'), findsOneWidget);
      expect(find.textContaining('耗时：42 ms'), findsOneWidget);
      expect(find.textContaining('样例条目一'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('source-test-result-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-test-result-dialog')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('启停切换、删除确认与优先级调整', (tester) async {
      final server = await _pumpPage(tester);
      await tester.tap(find.byKey(const ValueKey('source-toggle-rss1')));
      await tester.pumpAndSettle();
      expect(
        server.requests.any(
          (r) => r.method == 'POST' && r.url.path == '/api/admin/sources/rss1/disable',
        ),
        isTrue,
      );
      expect(find.text('已停用「官方公告」'), findsOneWidget);

      // 优先级下移：发送 PUT {priority}。
      await tester.tap(find.byKey(const ValueKey('source-down-searxng1')));
      await tester.pumpAndSettle();
      final putReq = server.requests.lastWhere(
        (r) => r.method == 'PUT' && r.url.path == '/api/admin/sources/searxng1',
      );
      final putBody = _jsonBody(putReq) as Map<String, dynamic>;
      expect(putBody['priority'], isA<num>());

      // 删除需确认。
      await tester.tap(find.byKey(const ValueKey('source-delete-rss-disabled')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-delete-dialog')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('source-delete-cancel')));
      await tester.pumpAndSettle();
      expect(
        server.requests.any((r) => r.method == 'DELETE'),
        isFalse,
      );
      await tester.tap(find.byKey(const ValueKey('source-delete-rss-disabled')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('source-delete-confirm')));
      await tester.pumpAndSettle();
      expect(
        server.requests.any(
          (r) =>
              r.method == 'DELETE' &&
              r.url.path == '/api/admin/sources/rss-disabled',
        ),
        isTrue,
      );
      expect(find.byKey(const ValueKey('source-card-rss-disabled')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('导入 OPML/JSON：解析错误提示与预览/导入计数', (tester) async {
      final server = await _pumpPage(tester);
      await tester.tap(find.byKey(const ValueKey('sources-import-open')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sources-import-dialog')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('sources-import-text')),
        '这不是 JSON 或 OPML',
      );
      await tester.tap(find.byKey(const ValueKey('sources-import-preview')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sources-import-error')), findsOneWidget);
      expect(find.textContaining('无法解析 JSON'), findsOneWidget);
      expect(
        server.requests.any((r) => r.url.path == '/api/admin/sources/import'),
        isFalse,
      );

      await tester.enterText(
        find.byKey(const ValueKey('sources-import-text')),
        '[{"name":"导入源一","url":"https://a.example/feed"},{"name":"导入源二","url":"https://b.example/feed"}]',
      );
      await tester.tap(find.byKey(const ValueKey('sources-import-preview')));
      await tester.pumpAndSettle();
      final previewReq = server.requests.lastWhere(
        (r) => r.url.path == '/api/admin/sources/import',
      );
      final previewBody = _jsonBody(previewReq) as Map<String, dynamic>;
      expect(previewBody['dry_run'], isTrue);
      expect((previewBody['sources'] as List).length, 2);
      expect(find.byKey(const ValueKey('sources-import-result')), findsOneWidget);
      expect(
        find.text('预览：可导入 2 条，跳过重复 1 条，错误 1 条'),
        findsOneWidget,
      );
      expect(find.textContaining('跳过重复：已有源'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('sources-import-confirm')));
      await tester.pumpAndSettle();
      final importReq = server.requests.lastWhere(
        (r) => r.url.path == '/api/admin/sources/import',
      );
      expect((_jsonBody(importReq) as Map<String, dynamic>)['dry_run'], isFalse);
      expect(
        find.text('已导入 2 条，跳过重复 1 条，错误 1 条'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('sources-import-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sources-import-dialog')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('授权导入：预览后确认写入并显示计数', (tester) async {
      final server = await _pumpPage(tester);
      await tester.tap(find.byKey(const ValueKey('authorized-import-open')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('authorized-import-dialog')), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('authorized-import-text')),
        'G1234 北京→上海 2026-12-25',
      );
      await tester.tap(find.byKey(const ValueKey('authorized-import-preview')));
      await tester.pumpAndSettle();
      final previewReq = server.requests.lastWhere(
        (r) => r.url.path == '/api/import/authorized',
      );
      final previewBody = _jsonBody(previewReq) as Map<String, dynamic>;
      expect(previewBody['preview'], isTrue);
      expect(previewBody.containsKey('confirm'), isFalse);
      expect(find.textContaining('预览：识别 1 条'), findsOneWidget);
      expect(find.textContaining('G1234 北京→上海 2026-12-25'), findsWidgets);
      expect(find.textContaining('已核实'), findsWidgets);
      expect(find.textContaining('截图来源仅作为来源标记'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('authorized-import-confirm')));
      await tester.pumpAndSettle();
      final confirmReq = server.requests.lastWhere(
        (r) => r.url.path == '/api/import/authorized',
      );
      final confirmBody = _jsonBody(confirmReq) as Map<String, dynamic>;
      expect(confirmBody['confirm'], isTrue);
      expect(confirmBody['items'], isA<List<dynamic>>());
      expect(find.text('已写入 1 条，跳过重复 0 条，失败 0 条'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('authorized-import-close')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('非管理员只读视图：调用成员接口、无写操作按钮、显示未授权垂类', (
      tester,
    ) async {
      final server = await _pumpPage(tester, isAdmin: false);
      expect(
        server.requests.any((r) => r.url.path == '/api/admin/sources'),
        isFalse,
      );
      expect(server.requests.any((r) => r.url.path == '/api/sources'), isTrue);
      expect(find.byKey(const ValueKey('sources-readonly-note')), findsOneWidget);
      expect(find.textContaining('仅管理员可以新增、编辑、启停或导入来源'), findsOneWidget);
      expect(find.text('官方公告'), findsOneWidget);
      expect(find.byKey(const ValueKey('sources-add')), findsNothing);
      expect(find.byKey(const ValueKey('sources-import-open')), findsNothing);
      expect(find.byKey(const ValueKey('source-edit-rss1')), findsNothing);
      expect(find.byKey(const ValueKey('source-test-rss1')), findsNothing);
      expect(find.byKey(const ValueKey('source-toggle-rss1')), findsNothing);
      expect(find.byKey(const ValueKey('source-delete-rss1')), findsNothing);
      expect(find.text('未授权 · 仅手工记录'), findsWidgets);
      expect(find.byKey(const ValueKey('authorized-import-open')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('管理员接口 403 时退回成员只读视图', (tester) async {
      final server = _Server()..adminForbidden = true;
      await _pumpPage(tester, isAdmin: true, server: server);
      expect(
        server.requests.any((r) => r.url.path == '/api/admin/sources'),
        isTrue,
      );
      expect(server.requests.any((r) => r.url.path == '/api/sources'), isTrue);
      expect(find.byKey(const ValueKey('sources-readonly-note')), findsOneWidget);
      expect(find.textContaining('管理员接口不可用'), findsOneWidget);
      expect(find.byKey(const ValueKey('sources-add')), findsNothing);
      expect(find.text('官方公告'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('旧服务端 404：显示「服务端尚未提供来源管理接口」空态而不崩溃', (
      tester,
    ) async {
      final server = _Server(withData: false)..allNotFound = true;
      await _pumpPage(tester, isAdmin: true, server: server);
      expect(find.byKey(const ValueKey('sources-unavailable')), findsOneWidget);
      expect(find.text('服务端尚未提供来源管理接口'), findsOneWidget);
      expect(find.byKey(const ValueKey('sources-retry')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('管理员 404 但成员接口可用时退回只读来源 + 垂类', (tester) async {
      final server = _Server();
      final baseService = server.service();
      var adminTried = false;
      final client = MockClient((request) async {
        if (request.url.path == '/api/admin/sources') {
          adminTried = true;
          return _json(404, <String, dynamic>{'error': 'not_found'});
        }
        if (request.url.path == '/api/sources') {
          return _json(200, <String, dynamic>{
            'sources': server.memberSources,
            'vertical': server.vertical,
            'integrations': server.integrations,
          });
        }
        if (request.url.path == '/api/briefings/today') {
          return _json(200, <String, dynamic>{
            'today': '2026-12-21',
            'briefing': null,
          });
        }
        return _json(404, <String, dynamic>{'error': 'not_found'});
      });
      final service = SourceRegistryService(
        baseUrl: 'http://sources.test/',
        apiKey: 'test-api-key',
        httpClient: client,
      );
      expect(baseService, isNotNull);
      tester.view.physicalSize = const Size(900, 6000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: SourcesManagementPage(service: service, isAdmin: true),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();
      expect(adminTried, isTrue);
      expect(find.byKey(const ValueKey('sources-unavailable')), findsNothing);
      expect(find.byKey(const ValueKey('sources-readonly-note')), findsOneWidget);
      expect(find.textContaining('已退回只读视图'), findsOneWidget);
      expect(find.text('官方公告'), findsOneWidget);
      expect(find.byKey(const ValueKey('vertical-card-express')), findsOneWidget);
      expect(find.byKey(const ValueKey('sources-add')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
