import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/llm_admin_page.dart';

/// v1.8 §7 Batch 4 / T17：管理员 LLM 路由面板（LlmAdminPage + LlmAdminApi）测试。
/// 用 MockClient 模拟 `server/src/routes/llm-admin.ts` 的真实端点与字段。

Map<String, dynamic> _sampleOverview({String chat = 'main'}) => <String, dynamic>{
      'version': 'abc123def',
      'updated_at': '2026-12-20T10:00:00.000Z',
      'persistence': <String, dynamic>{
        'enabled': true,
        'table': 'settings',
        'loaded_from_store': true,
        'last_save_ok': true,
      },
      'profiles': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'main',
          'model': 'gpt-4o-mini',
          'base_url': 'https://api.example.com/v1',
          'key_masked': 'sk-***1234',
          'configured': true,
          'enabled': true,
          'from_legacy': false,
          'capabilities': <String, dynamic>{
            'tools': true,
            'vision': true,
            'jsonMode': true,
            'stream': true,
            'maxContext': 128000,
          },
        },
        <String, dynamic>{
          'id': 'cheap',
          'model': 'qwen-turbo',
          'base_url': 'https://dashscope.example.com/v1',
          'key_masked': 'sk-***5678',
          'configured': true,
          'enabled': true,
          'from_legacy': true,
          'capabilities': <String, dynamic>{
            'tools': false,
            'vision': false,
            'jsonMode': true,
            'stream': true,
            'maxContext': 32000,
          },
        },
        <String, dynamic>{
          'id': 'vision',
          'model': 'gpt-4o',
          'base_url': 'https://api.example.com/v1',
          'key_masked': 'sk-***1234',
          'configured': true,
          'enabled': true,
          'capabilities': <String, dynamic>{'vision': true, 'tools': true, 'stream': true},
        },
        <String, dynamic>{
          'id': 'offline',
          'model': 'deepseek-chat',
          'base_url': 'https://api.deepseek.com/v1',
          'key_masked': '',
          'configured': false,
          'enabled': false,
          'capabilities': <String, dynamic>{},
        },
        <String, dynamic>{
          'id': 'keyless',
          'model': 'llama3',
          'base_url': 'http://localhost:11434/v1',
          'key_masked': '',
          'configured': false,
          'enabled': true,
          'capabilities': <String, dynamic>{'stream': true},
        },
      ],
      'routes': <String, dynamic>{
        'chat': chat,
        'cheap': 'cheap',
        'vision': 'vision',
        'embedding': null,
      },
      'features': <Map<String, dynamic>>[
        {'feature': 'chat', 'configuredProfileId': chat},
        {'feature': 'cheap', 'configuredProfileId': 'cheap'},
        {'feature': 'vision', 'configuredProfileId': 'vision'},
        {'feature': 'embedding', 'configuredProfileId': null},
      ],
      'fallback_order': ['cheap', 'main'],
      'disabled_profiles': ['offline'],
      'gray': <String, dynamic>{
        'chat': {'profile': 'cheap', 'percent': 10},
      },
      'shadow': <String, dynamic>{'chat': 'main'},
      'audit': <String, dynamic>{'buffer_size': 3, 'table': 'llm_route_audit'},
    };

http.Response _json(Map<String, dynamic> body, [int status = 200]) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    status,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

class _FakeAdminServer {
  _FakeAdminServer({Map<String, dynamic>? overview}) : overview = overview ?? _sampleOverview();

  Map<String, dynamic> overview;
  final List<http.Request> requests = <http.Request>[];
  int overviewFailures = 0;
  int saveFailures = 0;
  bool overviewForbidden = false;
  bool probeHttpError = false;
  bool probeAllFail = false;
  Map<String, dynamic>? lastSavedRoutes;
  int probeCalls = 0;

  http.Client get client => MockClient((http.Request request) async {
        requests.add(request);
        final path = request.url.path;
        if (path == '/api/admin/llm/overview' && request.method == 'GET') {
          if (overviewForbidden) {
            return _json({'error': 'forbidden', 'message': '仅管理员可访问'}, 403);
          }
          if (overviewFailures > 0) {
            overviewFailures--;
            return _json({'error': 'internal_error', 'message': '服务暂时不可用'}, 500);
          }
          return _json({'overview': overview});
        }
        if (path == '/api/admin/llm/routes' && request.method == 'PUT') {
          if (saveFailures > 0) {
            saveFailures--;
            return _json({'error': 'internal_error', 'message': '写入失败'}, 500);
          }
          final decoded = jsonDecode(request.body) as Map<String, dynamic>;
          final routes = Map<String, dynamic>.from(decoded['routes'] as Map);
          lastSavedRoutes = routes;
          final merged = Map<String, dynamic>.from(overview['routes'] as Map);
          routes.forEach((key, value) => merged[key] = value);
          overview = <String, dynamic>{
            ...overview,
            'routes': merged,
            'version': 'v-after-save',
            'updated_at': '2026-12-20T10:05:00.000Z',
          };
          return _json({'ok': true, 'overview': overview});
        }
        if (path == '/api/admin/llm/probe' && request.method == 'POST') {
          probeCalls++;
          if (probeHttpError) {
            return _json({'error': 'internal_error', 'message': '探测服务异常'}, 500);
          }
          final List<Map<String, dynamic>> results;
          if (probeAllFail) {
            results = <Map<String, dynamic>>[
              {'profile_id': 'main', 'model': 'gpt-4o-mini', 'reachable': false, 'error': 'timeout_after_10000ms'},
              {'profile_id': 'cheap', 'model': 'qwen-turbo', 'reachable': false, 'error': 'auth_failed'},
            ];
          } else {
            results = <Map<String, dynamic>>[
              {'profile_id': 'main', 'model': 'gpt-4o-mini', 'reachable': true, 'latency_ms': 180},
              {'profile_id': 'cheap', 'model': 'qwen-turbo', 'reachable': true, 'latency_ms': 60},
            ];
          }
          return _json({'results': results, 'overview': overview});
        }
        return _json({'error': 'not_found', 'message': 'not found'}, 404);
      });
}

Future<void> _pumpAdmin(
  WidgetTester tester,
  _FakeAdminServer server, {
  bool isAdmin = true,
  // 高一些的画布让 ListView 一次构建全部路由/候选模型/探测结果（避免懒加载导致 off-screen 未构建）。
  Size size = const Size(430, 2800),
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: LlmAdminPage(
        baseUrl: 'http://fake.local/',
        apiKey: 'test-key',
        isAdmin: isAdmin,
        httpClient: server.client,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

String _statusText(WidgetTester tester) {
  return tester.widget<Text>(find.byKey(const ValueKey('llm_admin_status'))).data ?? '';
}

String _routeValue(WidgetTester tester, String feature) {
  return tester.widget<DropdownButton<String>>(find.byKey(ValueKey('llm_admin_route_$feature'))).value ?? '';
}

Future<void> _selectRoute(WidgetTester tester, String feature, String label) async {
  await tester.tap(find.byKey(ValueKey('llm_admin_route_$feature')));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

void main() {
  group('LlmAdminPage 加载与展示', () {
    testWidgets('加载配置：展示各用途路由、候选模型、能力矩阵、运行信息与审计；带管理员 API Key', (tester) async {
      final server = _FakeAdminServer();
      await _pumpAdmin(tester, server);

      // 请求了真实端点并携带 X-API-Key。
      expect(server.requests, hasLength(1));
      final req = server.requests.single;
      expect(req.method, 'GET');
      expect(req.url.toString(), 'http://fake.local/api/admin/llm/overview');
      expect(req.headers['X-API-Key'], 'test-key');

      // 各用途路由（含 embedding: null → 自动/未指定）。
      expect(find.byKey(const ValueKey('llm_admin_route_chat')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_route_cheap')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_route_vision')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_route_embedding')), findsOneWidget);
      expect(_routeValue(tester, 'chat'), 'main');
      expect(_routeValue(tester, 'cheap'), 'cheap');
      expect(_routeValue(tester, 'vision'), 'vision');
      expect(_routeValue(tester, 'embedding'), '');

      expect(_statusText(tester), contains('已加载 4 条用途路由'));
      expect(_statusText(tester), contains('5 个候选模型'));

      // 候选模型与能力矩阵。
      expect(find.byKey(const ValueKey('llm_admin_profile_main')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_profile_cheap')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_profile_vision')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_profile_offline')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_profile_keyless')), findsOneWidget);
      // 'main · gpt-4o-mini' 同时出现在 main 档案卡与 vision 路由的选中项里。
      expect(find.text('main · gpt-4o-mini'), findsWidgets);
      expect(find.text('cheap · qwen-turbo'), findsWidgets);
      expect(find.text('旧环境变量'), findsOneWidget);
      expect(find.text('已禁用'), findsOneWidget);
      expect(find.text('未配置 Key'), findsOneWidget);
      expect(find.text('工具'), findsWidgets);
      expect(find.text('视觉'), findsWidgets);
      expect(find.text('上下文 128000'), findsOneWidget);
      expect(find.textContaining('sk-***1234'), findsWidgets);

      // 运行信息（只读）与审计信息。
      expect(find.byKey(const ValueKey('llm_admin_extras')), findsOneWidget);
      expect(find.textContaining('配置版本 abc123def'), findsOneWidget);
      expect(find.textContaining('持久化：已启用'), findsOneWidget);
      expect(find.textContaining('回退顺序：cheap → main'), findsOneWidget);
      expect(find.textContaining('灰度：chat → cheap 10%'), findsOneWidget);
      expect(find.textContaining('影子：chat → main'), findsOneWidget);
      expect(find.textContaining('审计缓冲 3 条'), findsOneWidget);

      // 未修改时保存按钮禁用。
      expect(
        tester.widget<FilledButton>(find.byKey(const ValueKey('llm_admin_save'))).onPressed,
        isNull,
      );
    });

    testWidgets('服务端返回预算/配额字段时展示该区块', (tester) async {
      final overview = _sampleOverview()
        ..['budget'] = <String, dynamic>{
          'daily_tokens': 200000,
          'daily_used': 12000,
          'reset_at': '04:00',
        };
      final server = _FakeAdminServer(overview: overview);
      await _pumpAdmin(tester, server);

      expect(find.text('预算 / 配额'), findsOneWidget);
      expect(find.textContaining('daily_tokens：200000'), findsOneWidget);
      expect(find.textContaining('daily_used：12000'), findsOneWidget);
      expect(find.textContaining('reset_at：04:00'), findsOneWidget);
    });

    testWidgets('空态：没有任何路由与候选模型时给出空态提示，保存按钮保持禁用', (tester) async {
      final overview = <String, dynamic>{
        'version': 'empty',
        'profiles': <dynamic>[],
        'routes': <String, dynamic>{},
        'features': <dynamic>[],
      };
      final server = _FakeAdminServer(overview: overview);
      await _pumpAdmin(tester, server);

      expect(find.byKey(const ValueKey('llm_admin_empty_routes')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_empty_profiles')), findsOneWidget);
      expect(find.text('服务端未返回任何用途路由配置'), findsOneWidget);
      expect(find.text('暂无候选模型，请先在服务端配置 LLM_PROFILES 或环境变量'), findsOneWidget);
      expect(_statusText(tester), contains('已加载 0 条用途路由'));
      expect(
        tester.widget<FilledButton>(find.byKey(const ValueKey('llm_admin_save'))).onPressed,
        isNull,
      );
    });

    testWidgets('加载失败显示错误态与重试按钮；点重试后恢复并展示配置', (tester) async {
      final server = _FakeAdminServer()..overviewFailures = 1;
      await _pumpAdmin(tester, server);

      expect(find.byKey(const ValueKey('llm_admin_error')), findsOneWidget);
      final errorText = tester.widget<Text>(find.byKey(const ValueKey('llm_admin_error'))).data!;
      expect(errorText, contains('服务暂时不可用'));
      expect(errorText, contains('HTTP 500'));
      expect(find.byKey(const ValueKey('llm_admin_retry')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_route_chat')), findsNothing);
      // 错误态不显示底部保存/测试操作栏。
      expect(find.byKey(const ValueKey('llm_admin_save')), findsNothing);
      expect(find.byKey(const ValueKey('llm_admin_test')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('llm_admin_retry')));
      await tester.pumpAndSettle();

      expect(server.requests.where((r) => r.url.path == '/api/admin/llm/overview').length, 2);
      expect(find.byKey(const ValueKey('llm_admin_error')), findsNothing);
      expect(find.byKey(const ValueKey('llm_admin_route_chat')), findsOneWidget);
      expect(_statusText(tester), contains('已加载 4 条用途路由'));
      expect(find.byKey(const ValueKey('llm_admin_save')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_test')), findsOneWidget);
    });
  });

  group('LlmAdminPage 编辑与保存', () {
    testWidgets('修改 chat 路由并保存：PUT payload 只包含变更项且格式正确，成功后重置草稿并提示', (tester) async {
      final server = _FakeAdminServer();
      await _pumpAdmin(tester, server);

      await _selectRoute(tester, 'chat', 'cheap · qwen-turbo');
      expect(_routeValue(tester, 'chat'), 'cheap');
      expect(find.textContaining('已修改：main → cheap'), findsOneWidget);

      final saveFinder = find.byKey(const ValueKey('llm_admin_save'));
      expect(tester.widget<FilledButton>(saveFinder).onPressed, isNotNull);

      await tester.tap(saveFinder);
      await tester.pumpAndSettle();

      final putRequests = server.requests.where((r) => r.method == 'PUT').toList();
      expect(putRequests, hasLength(1));
      final put = putRequests.single;
      expect(put.url.toString(), 'http://fake.local/api/admin/llm/routes');
      expect(put.headers['X-API-Key'], 'test-key');
      expect(jsonDecode(put.body), <String, dynamic>{
        'routes': <String, dynamic>{'chat': 'cheap'},
      });
      expect(server.lastSavedRoutes, <String, dynamic>{'chat': 'cheap'});

      // 保存成功后：状态提示成功、草稿与服务端最新配置对齐、保存按钮禁用。
      expect(_statusText(tester), contains('保存成功'));
      expect(_statusText(tester), contains('1 项路由'));
      expect(_routeValue(tester, 'chat'), 'cheap');
      expect(_routeValue(tester, 'vision'), 'vision');
      expect(find.textContaining('已修改：'), findsNothing);
      expect(tester.widget<FilledButton>(saveFinder).onPressed, isNull);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('路由已保存'), findsOneWidget);
    });

    testWidgets('选择“自动（未指定）”保存时发送 null；同时修改两个用途一起提交', (tester) async {
      final server = _FakeAdminServer();
      await _pumpAdmin(tester, server);

      await _selectRoute(tester, 'chat', '自动（未指定，按回退链选择）');
      await _selectRoute(tester, 'vision', 'main · gpt-4o-mini');
      expect(_routeValue(tester, 'chat'), '');
      expect(_routeValue(tester, 'vision'), 'main');

      await tester.tap(find.byKey(const ValueKey('llm_admin_save')));
      await tester.pumpAndSettle();

      expect(server.lastSavedRoutes, <String, dynamic>{'chat': null, 'vision': 'main'});
      final put = server.requests.singleWhere((r) => r.method == 'PUT');
      expect(jsonDecode(put.body), <String, dynamic>{
        'routes': <String, dynamic>{'chat': null, 'vision': 'main'},
      });
      expect(_routeValue(tester, 'chat'), '');
      expect(_routeValue(tester, 'vision'), 'main');
      expect(_statusText(tester), contains('保存成功'));
    });

    testWidgets('保存失败：保留用户修改与状态提示错误；再次点保存重试成功', (tester) async {
      final server = _FakeAdminServer()..saveFailures = 1;
      await _pumpAdmin(tester, server);

      await _selectRoute(tester, 'chat', 'cheap · qwen-turbo');
      await tester.tap(find.byKey(const ValueKey('llm_admin_save')));
      await tester.pumpAndSettle();

      expect(_statusText(tester), contains('保存失败'));
      expect(_statusText(tester), contains('写入失败'));
      expect(_statusText(tester), contains('HTTP 500'));
      // 草稿没有被重置：仍然是用户选择的 cheap，可再次保存。
      expect(_routeValue(tester, 'chat'), 'cheap');
      expect(find.textContaining('已修改：main → cheap'), findsOneWidget);
      final saveFinder = find.byKey(const ValueKey('llm_admin_save'));
      expect(tester.widget<FilledButton>(saveFinder).onPressed, isNotNull);
      expect(find.text('路由已保存'), findsNothing);

      await tester.tap(saveFinder);
      await tester.pumpAndSettle();

      expect(server.lastSavedRoutes, <String, dynamic>{'chat': 'cheap'});
      expect(_statusText(tester), contains('保存成功'));
      expect(_routeValue(tester, 'chat'), 'cheap');
      expect(tester.widget<FilledButton>(saveFinder).onPressed, isNull);
    });
  });

  group('LlmAdminPage 连通性测试', () {
    testWidgets('全部可达：提示连接正常、平均延迟与客户端耗时，并展示每个档案结果', (tester) async {
      final server = _FakeAdminServer();
      await _pumpAdmin(tester, server);

      await tester.tap(find.byKey(const ValueKey('llm_admin_test')));
      await tester.pumpAndSettle();

      expect(server.probeCalls, 1);
      final probe = server.requests.singleWhere((r) => r.url.path == '/api/admin/llm/probe');
      expect(probe.method, 'POST');
      expect(jsonDecode(probe.body), <String, dynamic>{});

      final status = _statusText(tester);
      expect(status, contains('连接正常'));
      expect(status, contains('2 个可达'));
      expect(status, contains('平均延迟 120ms'));
      expect(status, contains('耗时'));
      expect(status, contains('ms'));

      expect(find.byKey(const ValueKey('llm_admin_probe_main')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_probe_cheap')), findsOneWidget);
      expect(find.textContaining('main（gpt-4o-mini） · 可达 · 180ms'), findsOneWidget);
      expect(find.textContaining('cheap（qwen-turbo） · 可达 · 60ms'), findsOneWidget);
      expect(find.text('最近一次连通性测试'), findsOneWidget);
      expect(find.textContaining('2/2 可达'), findsOneWidget);

      // 测试不改变未保存的路由草稿 / 保存按钮状态。
      expect(tester.widget<FilledButton>(find.byKey(const ValueKey('llm_admin_save'))).onPressed, isNull);
    });

    testWidgets('全部不可达：提示连接失败与错误原因，不显示“连接正常”', (tester) async {
      final server = _FakeAdminServer()..probeAllFail = true;
      await _pumpAdmin(tester, server);

      await tester.tap(find.byKey(const ValueKey('llm_admin_test')));
      await tester.pumpAndSettle();

      final status = _statusText(tester);
      expect(status, contains('连接失败'));
      expect(status, contains('2 个模型不可达'));
      expect(status, contains('timeout_after_10000ms'));
      expect(status, contains('耗时'));
      expect(status, isNot(contains('连接正常')));

      expect(find.byKey(const ValueKey('llm_admin_probe_main')), findsOneWidget);
      expect(find.textContaining('main · 失败：timeout_after_10000ms'), findsOneWidget);
      expect(find.textContaining('cheap · 失败：auth_failed'), findsOneWidget);
      expect(find.textContaining('0/2 可达'), findsOneWidget);
    });

    testWidgets('探测请求本身失败（HTTP 500）：提示连接测试失败，不破坏已加载配置，可再次测试恢复', (tester) async {
      final server = _FakeAdminServer()..probeHttpError = true;
      await _pumpAdmin(tester, server);

      await tester.tap(find.byKey(const ValueKey('llm_admin_test')));
      await tester.pumpAndSettle();

      final status = _statusText(tester);
      expect(status, contains('连接测试失败'));
      expect(status, contains('探测服务异常'));
      expect(status, contains('HTTP 500'));
      // 已加载的路由与候选模型仍在。
      expect(find.byKey(const ValueKey('llm_admin_route_chat')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_profile_main')), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_probe_main')), findsNothing);

      // 服务恢复后可再次测试。
      server.probeHttpError = false;
      await tester.tap(find.byKey(const ValueKey('llm_admin_test')));
      await tester.pumpAndSettle();

      expect(server.probeCalls, 2);
      expect(_statusText(tester), contains('连接正常'));
      expect(find.byKey(const ValueKey('llm_admin_probe_main')), findsOneWidget);
    });
  });

  group('LlmAdminPage 权限', () {
    testWidgets('非管理员：只显示无权限提示，不发起任何请求，不展示管理入口', (tester) async {
      final server = _FakeAdminServer();
      await _pumpAdmin(tester, server, isAdmin: false);

      expect(find.byKey(const ValueKey('llm_admin_forbidden')), findsOneWidget);
      expect(find.text('仅管理员可访问'), findsOneWidget);
      expect(find.text('当前账号没有管理 LLM 路由的权限，请联系家庭管理员。'), findsOneWidget);
      expect(server.requests, isEmpty, reason: '非管理员不应触发任何管理 API 请求');
      expect(find.byKey(const ValueKey('llm_admin_route_chat')), findsNothing);
      expect(find.byKey(const ValueKey('llm_admin_save')), findsNothing);
      expect(find.byKey(const ValueKey('llm_admin_test')), findsNothing);
      expect(find.byKey(const ValueKey('llm_admin_refresh')), findsNothing);
    });

    testWidgets('服务端返回 403：同样降级为无权限提示，不展示管理数据', (tester) async {
      final server = _FakeAdminServer()..overviewForbidden = true;
      await _pumpAdmin(tester, server);

      expect(find.byKey(const ValueKey('llm_admin_forbidden')), findsOneWidget);
      expect(find.text('仅管理员可访问'), findsOneWidget);
      expect(find.byKey(const ValueKey('llm_admin_status')), findsNothing);
      expect(find.byKey(const ValueKey('llm_admin_route_chat')), findsNothing);
      expect(find.byKey(const ValueKey('llm_admin_save')), findsNothing);
      expect(find.byKey(const ValueKey('llm_admin_test')), findsNothing);
    });
  });
}
