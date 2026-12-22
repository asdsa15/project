import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/persona_settings_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/persona_service.dart';

// ---------------------------------------------------------------------------
// 内存版 /api/persona* 假后端：真实解析请求方法 / 路径 / 请求体并维护一份
// 视图状态，用于同时覆盖 PersonaService 的协议行为与设置页的交互流程。
// ---------------------------------------------------------------------------

Map<String, dynamic> _persona(String preset, String name, String tone) => <String, dynamic>{
      'preset': preset,
      'name': name,
      'identity': '$preset 身份',
      'tone': tone,
      'verbosity': 'short',
      'address': '你',
      'emoji': false,
      'catchphrase': '',
      'focus': <String>[],
      'advice_style': 'action',
      'avoid_words': <String>[],
      'custom_blocks': <Map<String, dynamic>>[],
    };

Map<String, dynamic> _defaultHuman() => <String, dynamic>{
      'nickname': '',
      'city': '',
      'occupation': '',
      'finance_goal': '',
      'sleep_target': '',
      'allergies': <String>[],
      'constraints': <Map<String, dynamic>>[],
    };

Map<String, dynamic> _defaultCaps() => <String, dynamic>{'web_search': true, 'personal_data': true};

http.Response _jsonResponse(int status, Object data) => http.Response.bytes(
      utf8.encode(jsonEncode(data)),
      status,
      headers: const <String, String>{'content-type': 'application/json; charset=utf-8'},
    );

class _FakePersonaApi {
  _FakePersonaApi() {
    _resetView();
  }

  final List<http.Request> requests = <http.Request>[];
  late Map<String, dynamic> view;
  int _memorySeq = 1;

  void _resetView() {
    _memorySeq = 1;
    view = <String, dynamic>{
      'presets': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'butler',
          'name': '小管家',
          'tagline': '稳重可靠的日常大管家',
          'example': '今天先处理哪一件？',
          'persona': _persona('butler', '小管家', 'calm'),
        },
        <String, dynamic>{
          'id': 'coach',
          'name': '教练',
          'tagline': '盯紧目标的行动教练',
          'example': '本周只做一件事，你选哪件？',
          'persona': _persona('coach', '阿练', 'direct'),
        },
        <String, dynamic>{
          'id': 'companion',
          'name': '知心朋友',
          'tagline': '温和的倾听者',
          'example': '听起来你今天有点累。',
          'persona': _persona('companion', '小暖', 'warm'),
        },
        <String, dynamic>{
          'id': 'minimal',
          'name': '极简助手',
          'tagline': '只说结论，不寒暄',
          'example': '本月结余 3200 元。',
          'persona': _persona('minimal', '小简', 'minimal'),
        },
        <String, dynamic>{
          'id': 'custom',
          'name': '自定义',
          'tagline': '完全按你的设定',
          'example': '你希望我怎么称呼你？',
          'persona': _persona('custom', '助手', 'calm'),
        },
      ],
      'persona': _persona('butler', '小管家', 'calm'),
      'human': <String, dynamic>{
        'nickname': '阿聪',
        'city': '杭州',
        'occupation': '产品经理',
        'finance_goal': '',
        'sleep_target': '',
        'allergies': <String>['花生'],
        'constraints': <Map<String, dynamic>>[
          <String, dynamic>{'text': '不在晚上十点后推送非紧急消息', 'expires_on': null},
        ],
      },
      'capabilities': _defaultCaps(),
      'memories': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'mem_1',
          'content': '我咖啡只喝美式，不加糖',
          'category': 'preference',
          'source': 'explicit',
          'active': true,
          'expired': false,
          'expires_at': null,
          'revoked_at': null,
          'created_at': '2026-12-01T02:00:00.000Z',
          'updated_at': '2026-12-01T02:00:00.000Z',
        },
      ],
      'memory_limit': 100,
      'today': '2026-12-20',
    };
  }

  Future<http.Response> handle(http.Request req) async {
    requests.add(req);
    final path = req.url.path;
    final method = req.method;

    if (method == 'GET' && path == '/api/persona') {
      return _jsonResponse(200, view);
    }
    if (method == 'PUT' && path == '/api/persona') {
      return _handlePut(req);
    }
    if (method == 'POST' && path == '/api/persona/memories') {
      return _handleAddMemory(req);
    }
    if (method == 'DELETE' && path.startsWith('/api/persona/memories/')) {
      return _handleRevoke(path.substring('/api/persona/memories/'.length));
    }
    if (method == 'POST' && path == '/api/persona/reset') {
      return _handleReset(req);
    }
    return _jsonResponse(404, <String, dynamic>{'error': 'not_found', 'message': '接口不存在'});
  }

  http.Response _handlePut(http.Request req) {
    final raw = req.body.isEmpty ? <String, dynamic>{} : (jsonDecode(req.body) as Map);
    final body = Map<String, dynamic>.from(raw);
    if (body.containsKey('preset')) {
      final id = body['preset'];
      final presets = (view['presets'] as List).cast<Map<String, dynamic>>();
      final preset = presets.firstWhere((p) => p['id'] == id);
      final p = Map<String, dynamic>.from(preset['persona'] as Map);
      p['preset'] = id;
      view['persona'] = p;
      view['human'] = _defaultHuman();
      view['capabilities'] = _defaultCaps();
    }
    if (body['persona'] is Map) {
      final p = Map<String, dynamic>.from(view['persona'] as Map);
      p.addAll(Map<String, dynamic>.from(body['persona'] as Map));
      view['persona'] = p;
    }
    if (body['human'] is Map) {
      final h = Map<String, dynamic>.from(view['human'] as Map);
      h.addAll(Map<String, dynamic>.from(body['human'] as Map));
      view['human'] = h;
    }
    if (body['capabilities'] is Map) {
      final c = Map<String, dynamic>.from(view['capabilities'] as Map);
      c.addAll(Map<String, dynamic>.from(body['capabilities'] as Map));
      view['capabilities'] = c;
    }
    return _jsonResponse(200, view);
  }

  http.Response _handleAddMemory(http.Request req) {
    final body = Map<String, dynamic>.from(jsonDecode(req.body) as Map);
    final content = (body['content'] ?? '').toString().trim();
    final expiresAt = body['expires_at'];
    if (content.isEmpty || content.length > 200) {
      return _jsonResponse(400, <String, dynamic>{'error': 'memory_invalid', 'message': '记忆内容需为 1-200 字'});
    }
    if (expiresAt != null && (expiresAt is! String || !expiresAt.contains('T'))) {
      // 服务端要求带时区的 ISO 时间；页面必须把日期转成当日 23:59:59+08:00。
      return _jsonResponse(400, <String, dynamic>{'error': 'memory_invalid', 'message': 'expires_at 需为 ISO8601 时间'});
    }
    final mem = <String, dynamic>{
      'id': 'mem_${++_memorySeq}',
      'content': content,
      'category': body['category'] ?? 'preference',
      'source': 'explicit',
      'active': true,
      'expired': false,
      'expires_at': expiresAt,
      'revoked_at': null,
      'created_at': '2026-12-20T10:00:00.000Z',
      'updated_at': '2026-12-20T10:00:00.000Z',
    };
    (view['memories'] as List).insert(0, mem);
    return _jsonResponse(201, <String, dynamic>{'memory': mem});
  }

  http.Response _handleRevoke(String id) {
    final memories = (view['memories'] as List).cast<Map<String, dynamic>>();
    final before = memories.length;
    memories.removeWhere((m) => m['id'] == id);
    if (memories.length == before) {
      return _jsonResponse(404, <String, dynamic>{'error': 'memory_not_found', 'message': '记忆不存在'});
    }
    return _jsonResponse(200, <String, dynamic>{'ok': true, 'id': id});
  }

  http.Response _handleReset(http.Request req) {
    final body = req.body.isEmpty ? <String, dynamic>{} : Map<String, dynamic>.from(jsonDecode(req.body) as Map);
    final scope = body['scope'] ?? 'settings';
    if (scope == 'settings' || scope == 'all') {
      view['persona'] = _persona('butler', '小管家', 'calm');
      view['human'] = _defaultHuman();
      view['capabilities'] = _defaultCaps();
    }
    if (scope == 'memories' || scope == 'all') {
      view['memories'] = <Map<String, dynamic>>[];
    }
    return _jsonResponse(200, view);
  }
}

PersonaService _serviceFor(_FakePersonaApi api) {
  final client = LifeOsApiClient(baseUrl: 'http://fake.local/', apiKey: 'test-key');
  return PersonaService(client, httpClient: MockClient(api.handle));
}

/// 让上一条 SnackBar 自然消失，避免底部浮层遮挡后续要点击的按钮。
Future<void> _dismissSnack(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pumpAndSettle();
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

Future<void> _pumpPage(WidgetTester tester, _FakePersonaApi api) async {
  // 页面较长（预设 + 人设 + 画像 + 能力 + 记忆 + 恢复默认），给测试窗口足够高度，
  // 让所有控件都在同一屏内完成真实命中测试（SnackBar 仍会自动消失）。
  tester.view.physicalSize = const Size(1200, 2600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final client = LifeOsApiClient(baseUrl: 'http://fake.local/', apiKey: 'test-key');
  final service = PersonaService(client, httpClient: MockClient(api.handle));
  await tester.pumpWidget(MaterialApp(home: PersonaSettingsPage(client: client, service: service)));
  await tester.pumpAndSettle();
}

String _fieldText(WidgetTester tester, String key) =>
    tester.widget<TextField>(find.byKey(Key(key))).controller!.text;

void main() {
  group('PersonaService', () {
    test('fetch 解析预设、人设、画像、能力、有效记忆与默认能力', () async {
      final api = _FakePersonaApi();
      final svc = _serviceFor(api);

      final view = await svc.fetch();

      expect(api.requests.single.method, 'GET');
      expect(api.requests.single.url.toString(), 'http://fake.local/api/persona');
      expect(api.requests.single.headers['X-API-Key'], 'test-key');
      expect(view.presets.map((p) => p.id).toList(), <String>['butler', 'coach', 'companion', 'minimal', 'custom']);
      expect(view.presets[1].name, '教练');
      expect(view.presets[1].tagline, '盯紧目标的行动教练');
      expect(view.presets[1].example, '本周只做一件事，你选哪件？');
      expect(view.presets[1].persona.name, '阿练');
      String presetName(String id) => view.presets.firstWhere((p) => p.id == id).name;
      expect(presetName('butler'), '小管家');
      expect(presetName('coach'), '教练');
      expect(presetName('companion'), '知心朋友');
      expect(presetName('minimal'), '极简助手');
      expect(presetName('custom'), '自定义');
      expect(view.persona.name, '小管家');
      expect(view.persona.tone, 'calm');
      expect(view.persona.customBlocks, isEmpty);
      expect(view.human.nickname, '阿聪');
      expect(view.human.city, '杭州');
      expect(view.human.allergies, <String>['花生']);
      expect(view.human.constraints.single.text, '不在晚上十点后推送非紧急消息');
      expect(view.human.constraints.single.expiresOn, isNull);
      expect(view.capabilities.webSearch, isTrue);
      expect(view.capabilities.personalData, isTrue);
      expect(view.memories.single.id, 'mem_1');
      expect(view.memories.single.content, '我咖啡只喝美式，不加糖');
      expect(view.memories.single.source, 'explicit');
      expect(view.memories.single.active, isTrue);
      expect(view.memories.single.expiresAt, isNull);
      expect(view.memoryLimit, 100);
      expect(view.today, '2026-12-20');
    });

    test('save 发送 PUT /api/persona，部分补丁不误触发整份重置', () async {
      final api = _FakePersonaApi();
      final svc = _serviceFor(api);

      final afterPreset = await svc.save(preset: 'coach');
      expect(api.requests.last.method, 'PUT');
      expect(api.requests.last.url.path, '/api/persona');
      expect((jsonDecode(api.requests.last.body) as Map), <String, dynamic>{'preset': 'coach'});
      expect(afterPreset.persona.preset, 'coach');
      expect(afterPreset.persona.name, '阿练');
      expect(afterPreset.human.nickname, isEmpty);
      expect(afterPreset.capabilities.webSearch, isTrue);

      final afterPatch = await svc.save(persona: <String, dynamic>{
        'name': '我的AI',
        'catchphrase': '节奏放慢',
        'tone': 'warm',
        'focus': <String>['finance'],
        'custom_blocks': <Map<String, dynamic>>[
          <String, dynamic>{'label': '理财纪律', 'value': '先给结论再给理由', 'limit': 300},
        ],
      });
      final sent = jsonDecode(api.requests.last.body) as Map<String, dynamic>;
      expect(sent.containsKey('preset'), isFalse);
      expect((sent['persona'] as Map)['name'], '我的AI');
      expect((sent['persona'] as Map).containsKey('preset'), isFalse);
      expect(afterPatch.persona.preset, 'coach');
      expect(afterPatch.persona.name, '我的AI');
      expect(afterPatch.persona.catchphrase, '节奏放慢');
      expect(afterPatch.persona.tone, 'warm');
      expect(afterPatch.persona.focus, <String>['finance']);
      expect(afterPatch.persona.customBlocks.single.label, '理财纪律');

      final afterHuman = await svc.save(human: <String, dynamic>{
        'nickname': '阿聪',
        'constraints': <Map<String, dynamic>>[
          <String, dynamic>{'text': '周日不谈工作', 'expires_on': '2026-12-31'},
          <String, dynamic>{'text': '长期不吃辣', 'expires_on': null},
        ],
      });
      final sentHuman = jsonDecode(api.requests.last.body) as Map<String, dynamic>;
      expect((sentHuman['human'] as Map)['nickname'], '阿聪');
      expect(afterHuman.human.constraints.first.expiresOn, '2026-12-31');
      expect(afterHuman.human.constraints.last.expiresOn, isNull);

      final afterCaps = await svc.save(capabilities: <String, dynamic>{'web_search': false, 'personal_data': true});
      expect((jsonDecode(api.requests.last.body) as Map)['capabilities'], <String, dynamic>{'web_search': false, 'personal_data': true});
      expect(afterCaps.capabilities.webSearch, isFalse);
      expect(afterCaps.capabilities.personalData, isTrue);
    });

    test('addMemory 显式写入（带到期时间）并返回新记忆', () async {
      final api = _FakePersonaApi();
      final svc = _serviceFor(api);

      final m = await svc.addMemory(
        content: '我晚上十点后不看工作消息',
        category: 'schedule',
        expiresAt: '2026-12-31T23:59:59+08:00',
      );

      expect(api.requests.last.method, 'POST');
      expect(api.requests.last.url.path, '/api/persona/memories');
      expect(jsonDecode(api.requests.last.body), <String, dynamic>{
        'content': '我晚上十点后不看工作消息',
        'category': 'schedule',
        'expires_at': '2026-12-31T23:59:59+08:00',
      });
      expect(m.id, 'mem_2');
      expect(m.content, '我晚上十点后不看工作消息');
      expect(m.category, 'schedule');
      expect(m.source, 'explicit');
      expect(m.active, isTrue);
      expect(m.expired, isFalse);
      expect(m.expiresAt, '2026-12-31T23:59:59+08:00');
      expect((api.view['memories'] as List).first['id'], 'mem_2');

      final plain = await svc.addMemory(content: '我不喝含糖饮料');
      expect(jsonDecode(api.requests.last.body), <String, dynamic>{
        'content': '我不喝含糖饮料',
        'category': 'preference',
      });
      expect(plain.id, 'mem_3');
      expect(plain.expiresAt, isNull);
    });

    test('revokeMemory 走 DELETE 且不带 JSON 内容类型；未知 id 抛 ApiException', () async {
      final api = _FakePersonaApi();
      final svc = _serviceFor(api);

      await svc.revokeMemory('mem_1');
      final req = api.requests.last;
      expect(req.method, 'DELETE');
      expect(req.url.path, '/api/persona/memories/mem_1');
      expect(req.body, isEmpty);
      final headerKeys = req.headers.keys.map((k) => k.toLowerCase()).toSet();
      expect(headerKeys.contains('content-type'), isFalse);
      expect(req.headers['X-API-Key'], 'test-key');
      expect((api.view['memories'] as List), isEmpty);

      await expectLater(
        svc.revokeMemory('mem_404'),
        throwsA(isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 404)
            .having((e) => e.message, 'message', '记忆不存在')),
      );
    });

    test('reset 支持 settings / memories / all 三种范围', () async {
      final api = _FakePersonaApi();
      final svc = _serviceFor(api);

      await svc.save(preset: 'coach');
      final settings = await svc.reset();
      expect(api.requests.last.method, 'POST');
      expect(api.requests.last.url.path, '/api/persona/reset');
      expect(jsonDecode(api.requests.last.body), <String, dynamic>{'scope': 'settings'});
      expect(settings.persona.preset, 'butler');
      expect(settings.persona.name, '小管家');
      expect(settings.memories.single.id, 'mem_1');

      final memories = await svc.reset(scope: 'memories');
      expect(memories.memories, isEmpty);
      expect(memories.persona.name, '小管家');

      await svc.addMemory(content: '临时记忆');
      await svc.save(preset: 'minimal');
      final all = await svc.reset(scope: 'all');
      expect(all.persona.preset, 'butler');
      expect(all.memories, isEmpty);
      expect(all.capabilities.webSearch, isTrue);
      expect(all.capabilities.personalData, isTrue);
    });

    test('错误响应：优先 message，其次 error，非 JSON 给出通用提示', () async {
      final unauthorized = PersonaService(
        LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: ''),
        httpClient: MockClient((_) async => _jsonResponse(401, <String, dynamic>{'error': 'unauthorized', 'message': '请先登录'})),
      );
      await expectLater(
        unauthorized.fetch(),
        throwsA(isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 401)
            .having((e) => e.message, 'message', '请先登录')),
      );

      final bare = PersonaService(
        LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'k'),
        httpClient: MockClient((_) async => _jsonResponse(400, <String, dynamic>{'error': 'persona_limit'})),
      );
      await expectLater(
        bare.save(persona: <String, dynamic>{'name': 'x'}),
        throwsA(isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 400)
            .having((e) => e.message, 'message', 'persona_limit')),
      );

      final broken = PersonaService(
        LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'k'),
        httpClient: MockClient((_) async => http.Response('oops', 500)),
      );
      await expectLater(
        broken.fetch(),
        throwsA(isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 500)
            .having((e) => e.message, 'message', '请求失败')),
      );
    });
  });

  group('PersonaSettingsPage', () {
    testWidgets('初始化：加载预设卡片、当前人设、画像、记忆与默认能力', (WidgetTester tester) async {
      final api = _FakePersonaApi();
      await _pumpPage(tester, api);

      expect(find.text('AI 人设与记忆'), findsOneWidget);
      expect(find.text('预设人设'), findsOneWidget);
      for (final id in <String>['butler', 'coach', 'companion', 'minimal', 'custom']) {
        expect(find.byKey(Key('persona_preset_$id')), findsOneWidget);
      }
      expect(find.text('稳重可靠的日常大管家'), findsOneWidget);
      expect(find.text('盯紧目标的行动教练'), findsOneWidget);
      expect(find.text('示例：本周只做一件事，你选哪件？'), findsOneWidget);

      expect(_fieldText(tester, 'persona_name'), '小管家');
      expect(_fieldText(tester, 'persona_nickname'), '阿聪');
      expect(_fieldText(tester, 'persona_city'), '杭州');
      expect(_fieldText(tester, 'persona_avoid'), '');
      expect(find.byKey(const Key('persona_constraint_0')), findsOneWidget);
      expect(_fieldText(tester, 'persona_constraint_0'), '不在晚上十点后推送非紧急消息');

      await _reveal(tester, find.byKey(const Key('persona_memory_input')));
      expect(find.text('显式记忆（1/100）'), findsOneWidget);
      expect(find.text('我咖啡只喝美式，不加糖'), findsOneWidget);

      final webSwitch = tester.widget<SwitchListTile>(find.byKey(const Key('persona_cap_web_search')));
      final dataSwitch = tester.widget<SwitchListTile>(find.byKey(const Key('persona_cap_personal_data')));
      expect(webSwitch.value, isTrue);
      expect(dataSwitch.value, isTrue);
    });

    testWidgets('编辑人设并保存：关注重点、口头禅、自定义规则块随 PUT 提交', (WidgetTester tester) async {
      final api = _FakePersonaApi();
      await _pumpPage(tester, api);

      await _reveal(tester, find.byKey(const Key('persona_focus_finance')));
      await tester.tap(find.byKey(const Key('persona_focus_finance')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('persona_focus_health')));
      await tester.pump();

      await tester.enterText(find.byKey(const Key('persona_catchphrase')), '慢一点，稳一点');
      await _reveal(tester, find.byKey(const Key('persona_add_block')));
      // 最多 5 个：点满 5 次后「添加规则块」按钮被禁用。
      for (var i = 0; i < 5; i++) {
        await tester.tap(find.byKey(const Key('persona_add_block')));
        await tester.pump();
      }
      expect(find.text('自定义规则块（5/5）'), findsOneWidget);
      expect(find.byKey(const Key('persona_block_value_4')), findsOneWidget);
      expect(find.byKey(const Key('persona_block_value_5')), findsNothing);
      final addButton = tester.widget<TextButton>(find.byKey(const Key('persona_add_block')));
      expect(addButton.onPressed, isNull);

      await tester.enterText(find.byKey(const Key('persona_block_label_0')), '理财纪律');
      await tester.enterText(find.byKey(const Key('persona_block_description_0')), '先结论后理由');
      await tester.enterText(find.byKey(const Key('persona_block_value_0')), '先给结论，再给不超过三条的理由');
      await tester.enterText(
        find.byKey(const Key('persona_block_value_1')),
        '这条只填了内容没有名称，应被前端拦截',
      );

      await _reveal(tester, find.byKey(const Key('persona_save')));
      await tester.tap(find.byKey(const Key('persona_save')));
      await tester.pumpAndSettle();
      expect(find.text('自定义规则块需要填写名称'), findsOneWidget);
      expect(api.requests.where((r) => r.method == 'PUT'), isEmpty);

      // 清理空块：删除 1-4，只保留 0 号规则块。
      for (var i = 4; i >= 1; i--) {
        final remove = find.byKey(Key('persona_remove_block_$i'));
        await _reveal(tester, remove);
        await tester.tap(remove);
        await tester.pump();
      }
      expect(find.text('自定义规则块（1/5）'), findsOneWidget);
      await _dismissSnack(tester);

      await _reveal(tester, find.byKey(const Key('persona_save')));
      await tester.tap(find.byKey(const Key('persona_save')));
      await tester.pumpAndSettle();
      expect(find.text('人设已保存'), findsOneWidget);

      final put = api.requests.last;
      expect(put.method, 'PUT');
      expect(put.url.path, '/api/persona');
      final sent = jsonDecode(put.body) as Map<String, dynamic>;
      expect(sent.containsKey('preset'), isFalse);
      final persona = sent['persona'] as Map<String, dynamic>;
      expect(persona['name'], '小管家');
      expect(persona['catchphrase'], '慢一点，稳一点');
      expect(persona['tone'], 'calm');
      expect(persona['focus'], unorderedEquals(<String>['finance', 'health']));
      expect((persona['custom_blocks'] as List).single, <String, dynamic>{
        'label': '理财纪律',
        'description': '先结论后理由',
        'value': '先给结论，再给不超过三条的理由',
        'limit': 300,
      });
      expect(api.view['persona']['catchphrase'], '慢一点，稳一点');
      await _dismissSnack(tester);
    });

    testWidgets('切换预设需确认并整份应用；保存画像约束与内置能力开关', (WidgetTester tester) async {
      final api = _FakePersonaApi();
      await _pumpPage(tester, api);

      await _reveal(tester, find.byKey(const Key('persona_preset_coach')));
      await tester.tap(find.byKey(const Key('persona_preset_coach')));
      await tester.pumpAndSettle();
      expect(find.text('切换为「教练」预设？'), findsOneWidget);
      // 取消不应发请求。
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(api.requests.where((r) => r.method == 'PUT'), isEmpty);

      await tester.tap(find.byKey(const Key('persona_preset_coach')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('切换'));
      await tester.pumpAndSettle();
      expect(find.text('已切换为「教练」预设'), findsOneWidget);
      final put = api.requests.last;
      expect(jsonDecode(put.body), <String, dynamic>{'preset': 'coach'});
      expect(_fieldText(tester, 'persona_name'), '阿练');
      expect(_fieldText(tester, 'persona_nickname'), '');
      final coachCard = tester.widget<InkWell>(find.byKey(const Key('persona_preset_coach')));
      expect(coachCard.onTap, isNotNull);
      await _dismissSnack(tester);

      // 编辑画像 + 约束并保存。
      await tester.enterText(find.byKey(const Key('persona_nickname')), '阿聪');
      await tester.enterText(find.byKey(const Key('persona_allergies')), '花生、酒精');
      await _reveal(tester, find.byKey(const Key('persona_add_constraint')));
      await tester.tap(find.byKey(const Key('persona_add_constraint')));
      await tester.pump();
      // coach 预设把画像整份恢复了默认（无约束），所以新约束是第 0 条。
      expect(find.byKey(const Key('persona_constraint_0')), findsOneWidget);
      expect(find.byKey(const Key('persona_constraint_1')), findsNothing);
      await tester.enterText(find.byKey(const Key('persona_constraint_0')), '周日不谈工作');
      await _reveal(tester, find.byKey(const Key('persona_save_human')));
      await tester.tap(find.byKey(const Key('persona_save_human')));
      await tester.pumpAndSettle();
      expect(find.text('画像与边界已保存'), findsOneWidget);
      final humanSent = (jsonDecode(api.requests.last.body) as Map<String, dynamic>)['human'] as Map<String, dynamic>;
      expect(humanSent['nickname'], '阿聪');
      expect(humanSent['allergies'], <String>['花生', '酒精']);
      expect(humanSent['constraints'], <Map<String, dynamic>>[
        <String, dynamic>{'text': '周日不谈工作', 'expires_on': null},
      ]);
      await _dismissSnack(tester);

      // 关闭联网搜索 → 立即 PUT capabilities，数据感知仍为 true。
      await _reveal(tester, find.byKey(const Key('persona_cap_web_search')));
      await tester.tap(find.byKey(const Key('persona_cap_web_search')));
      await tester.pumpAndSettle();
      expect(find.text('内置能力设置已保存'), findsOneWidget);
      final capsSent = (jsonDecode(api.requests.last.body) as Map<String, dynamic>)['capabilities'];
      expect(capsSent, <String, dynamic>{'web_search': false, 'personal_data': true});
      expect(tester.widget<SwitchListTile>(find.byKey(const Key('persona_cap_web_search'))).value, isFalse);
      expect(tester.widget<SwitchListTile>(find.byKey(const Key('persona_cap_personal_data'))).value, isTrue);
      await _dismissSnack(tester);
    });

    testWidgets('显式记忆：写入新记忆、撤销旧记忆并刷新列表', (WidgetTester tester) async {
      final api = _FakePersonaApi();
      await _pumpPage(tester, api);

      await _reveal(tester, find.byKey(const Key('persona_memory_input')));
      await tester.enterText(find.byKey(const Key('persona_memory_input')), '我周末早上不打工作时间电话');
      await _reveal(tester, find.byKey(const Key('persona_add_memory')));
      await tester.tap(find.byKey(const Key('persona_add_memory')));
      await tester.pumpAndSettle();
      expect(find.text('记忆已写入'), findsOneWidget);

      final post = api.requests.lastWhere((r) => r.method == 'POST' && r.url.path == '/api/persona/memories');
      expect(jsonDecode(post.body), <String, dynamic>{
        'content': '我周末早上不打工作时间电话',
        'category': 'preference',
      });
      expect(find.text('显式记忆（2/100）'), findsOneWidget);
      await _reveal(tester, find.text('我周末早上不打工作时间电话'));
      expect(find.text('我周末早上不打工作时间电话'), findsOneWidget);
      expect(_fieldText(tester, 'persona_memory_input'), isEmpty);
      await _dismissSnack(tester);

      final revoke = find.byKey(const Key('persona_revoke_mem_1'));
      await _reveal(tester, revoke);
      await tester.tap(revoke);
      await tester.pumpAndSettle();
      expect(find.text('已撤销该条记忆'), findsOneWidget);
      final del = api.requests.lastWhere((r) => r.method == 'DELETE');
      expect(del.url.path, '/api/persona/memories/mem_1');
      expect(find.text('我咖啡只喝美式，不加糖'), findsNothing);
      expect(find.text('显式记忆（1/100）'), findsOneWidget);
      await _dismissSnack(tester);

      // 空内容前端拦截，不发请求。
      final before = api.requests.length;
      await _reveal(tester, find.byKey(const Key('persona_add_memory')));
      await tester.tap(find.byKey(const Key('persona_add_memory')));
      await tester.pumpAndSettle();
      expect(find.text('请填写记忆内容'), findsOneWidget);
      expect(api.requests.length, before);
      await _dismissSnack(tester);
    });

    testWidgets('恢复默认：设置恢复保留记忆、清空记忆、全部重置都需确认', (WidgetTester tester) async {
      final api = _FakePersonaApi();
      await _pumpPage(tester, api);

      // 先把人设改成 coach，验证 settings 重置会回到 butler 且保留记忆。
      await _reveal(tester, find.byKey(const Key('persona_preset_coach')));
      await tester.tap(find.byKey(const Key('persona_preset_coach')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('切换'));
      await tester.pumpAndSettle();
      expect(_fieldText(tester, 'persona_name'), '阿练');
      await _dismissSnack(tester);

      await _reveal(tester, find.byKey(const Key('persona_reset_settings')));
      await tester.tap(find.byKey(const Key('persona_reset_settings')));
      await tester.pumpAndSettle();
      expect(find.text('恢复默认？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(_fieldText(tester, 'persona_name'), '阿练');

      await tester.tap(find.byKey(const Key('persona_reset_settings')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '恢复默认'));
      await tester.pumpAndSettle();
      expect(find.text('人设、画像与内置能力已恢复默认'), findsOneWidget);
      expect(jsonDecode(api.requests.last.body), <String, dynamic>{'scope': 'settings'});
      expect(_fieldText(tester, 'persona_name'), '小管家');
      expect(find.text('我咖啡只喝美式，不加糖'), findsOneWidget);
      await _dismissSnack(tester);

      await _reveal(tester, find.byKey(const Key('persona_reset_memories')));
      await tester.tap(find.byKey(const Key('persona_reset_memories')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '恢复默认'));
      await tester.pumpAndSettle();
      expect(find.text('显式记忆已清空'), findsOneWidget);
      expect(jsonDecode(api.requests.last.body), <String, dynamic>{'scope': 'memories'});
      expect(find.text('显式记忆（0/100）'), findsOneWidget);
      expect(find.text('我咖啡只喝美式，不加糖'), findsNothing);
      await _dismissSnack(tester);

      // 添加一条记忆后执行「全部恢复默认」。
      await _reveal(tester, find.byKey(const Key('persona_memory_input')));
      await tester.enterText(find.byKey(const Key('persona_memory_input')), '会随全部重置被清掉的记忆');
      await _reveal(tester, find.byKey(const Key('persona_add_memory')));
      await tester.tap(find.byKey(const Key('persona_add_memory')));
      await tester.pumpAndSettle();
      await _dismissSnack(tester);

      await _reveal(tester, find.byKey(const Key('persona_reset_all')));
      await tester.tap(find.byKey(const Key('persona_reset_all')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '恢复默认'));
      await tester.pumpAndSettle();
      expect(find.text('已全部恢复默认'), findsOneWidget);
      expect(jsonDecode(api.requests.last.body), <String, dynamic>{'scope': 'all'});
      expect(find.text('显式记忆（0/100）'), findsOneWidget);
      expect(find.text('会随全部重置被清掉的记忆'), findsNothing);
      await _dismissSnack(tester);
    });

    testWidgets('加载失败展示错误与重试；重试成功后渲染设置', (WidgetTester tester) async {
      var fail = true;
      final api = _FakePersonaApi();
      final client = LifeOsApiClient(baseUrl: 'http://fake.local', apiKey: 'test-key');
      final service = PersonaService(
        client,
        httpClient: MockClient((req) async {
          if (fail) {
            return _jsonResponse(503, <String, dynamic>{'error': 'unavailable', 'message': '服务暂时不可用'});
          }
          return api.handle(req);
        }),
      );
      await tester.pumpWidget(MaterialApp(home: PersonaSettingsPage(client: client, service: service)));
      await tester.pumpAndSettle();
      expect(find.text('加载人设设置失败'), findsOneWidget);
      expect(find.text('服务暂时不可用'), findsOneWidget);

      fail = false;
      await tester.tap(find.byKey(const Key('persona_retry')));
      await tester.pumpAndSettle();
      expect(find.text('AI 人设与记忆'), findsOneWidget);
      expect(find.byKey(const Key('persona_preset_butler')), findsOneWidget);
      expect(_fieldText(tester, 'persona_name'), '小管家');
    });
  });
}
