import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';

import 'package:lifeos_app/features/pickup_cards/pickup_cards_page.dart';
import 'package:lifeos_app/services/app_state.dart';

const String _jsonType = 'application/json; charset=utf-8';

Map<String, dynamic> _cardA() => <String, dynamic>{
      'id': 'card-a',
      'owner_id': 'me',
      'owner_name': '我',
      'assignee_id': null,
      'assignee_name': null,
      'title': '取件码为：123456 的包裹',
      'station': '菜鸟驿站 8-2-3018',
      'pickup_by': '2030-01-02T12:00:00.000Z',
      'note': '取件码 654321',
      'status': 'open',
      'version': 1,
      'close_reason': null,
      'created_at': '2026-12-26T10:00:00.000Z',
      'updated_at': '2026-12-26T10:00:00.000Z',
      'is_owner': true,
      'is_assignee': false,
      'can_accept': false,
      'can_feedback': false,
      'can_owner_act': true,
      'can_urge': true,
      'reminders_for_me': <dynamic>[],
      'reminders': <dynamic>[],
      'owner_context': <String, dynamic>{
        'package_id': 'p1',
        'package_status': 'pickup',
        'package_exists': true,
        'logistics_state': 'pickup',
      },
      'owner_check_required': false,
    };

Map<String, dynamic> _cardB({required bool accepted}) => <String, dynamic>{
      'id': 'card-b',
      'owner_id': 'mom',
      'owner_name': '妈妈',
      'assignee_id': accepted ? 'sister' : null,
      'assignee_name': accepted ? '妹妹' : null,
      'title': '社区团购',
      'station': '东门驿站',
      'pickup_by': '2030-01-02T12:00:00.000Z',
      'note': '请放门口',
      'status': accepted ? 'accepted' : 'open',
      'version': accepted ? 2 : 1,
      'close_reason': null,
      'created_at': '2026-12-26T10:00:00.000Z',
      'updated_at': accepted ? '2026-12-26T10:05:00.000Z' : '2026-12-26T10:00:00.000Z',
      'accepted_at': accepted ? '2026-12-26T10:05:00.000Z' : null,
      'is_owner': false,
      'is_assignee': false,
      'can_accept': !accepted,
      'can_feedback': false,
      'can_owner_act': false,
      'can_urge': false,
      'reminders_for_me': <dynamic>[],
      'reminders': <dynamic>[],
      'owner_context': null,
      'owner_check_required': false,
    };

Future<void> _writeJson(HttpResponse response, Object body, {int status = 200}) async {
  response.statusCode = status;
  response.headers.set(HttpHeaders.contentTypeHeader, _jsonType);
  response.write(jsonEncode(body));
  await response.close();
}

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  int attempts = 60,
}) async {
  for (var i = 0; i < attempts; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await tester.pump(const Duration(milliseconds: 60));
    if (finder.evaluate().isNotEmpty) {
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      return;
    }
  }
  fail('等待界面元素超时: $finder');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  var acceptedByOther = false;
  var acceptPosts = 0;
  var detailGets = 0;
  final postBodies = <Object?>[];

  setUpAll(() async {
    HttpOverrides.global = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final path = request.uri.path;
      final method = request.method;
      if (method == 'POST') {
        final text = await utf8.decoder.bind(request).join();
        postBodies.add(text.isEmpty ? null : jsonDecode(text));
      }
      if (method == 'GET' && path == '/api/pickup-cards') {
        final role = request.uri.queryParameters['role'] ?? 'all';
        final cards = <Map<String, dynamic>>[];
        if (role == 'all' || role == 'owner') cards.add(_cardA());
        if (role == 'all' || role == 'open') {
          if (!acceptedByOther) cards.add(_cardB(accepted: false));
        }
        if (role == 'all' || role == 'assignee') {
          if (acceptedByOther) {
            // 当前查看者不是接手人，所以“我接手的”里没有这张卡。
          }
        }
        await _writeJson(request.response, <String, dynamic>{
          'cards': cards,
          'server_time': '2026-12-26T10:06:00.000Z',
        });
        return;
      }
      if (method == 'GET' && path == '/api/pickup-cards/card-b') {
        detailGets++;
        await _writeJson(request.response, <String, dynamic>{
          'card': _cardB(accepted: acceptedByOther),
          'seen_reminder_ids': <String>[],
          'server_time': '2026-12-26T10:06:00.000Z',
        });
        return;
      }
      if (method == 'POST' && path == '/api/pickup-cards/card-b/accept') {
        acceptPosts++;
        acceptedByOther = true;
        await _writeJson(
          request.response,
          <String, dynamic>{
            'error': 'version_conflict',
            'message': '代取卡已被更新，请刷新后重试',
            'card': _cardB(accepted: true),
          },
          status: 409,
        );
        return;
      }
      await _writeJson(request.response, <String, dynamic>{
        'error': 'not_found',
        'message': '测试服务器未实现: $method $path',
      }, status: 404);
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
  });

  tearDown(() {
    acceptedByOther = false;
    acceptPosts = 0;
    detailGets = 0;
    postBodies.clear();
  });

  testWidgets('家庭代取列表脱敏展示，接手冲突后自动刷新最新状态', (tester) async {
    await tester.runAsync(() async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3.0;
    });
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = AppState();
    state.serverUrl = 'http://127.0.0.1:${server.port}';
    state.apiKey = 'test-key';
    state.currentMember = <String, dynamic>{'id': 'me', 'name': '我'};

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: PickupCardsPage(state: state),
    ));
    await _pumpUntilFound(tester, find.byKey(const ValueKey('pickup_card_card-b')));

    expect(find.byKey(const ValueKey('pickup_card_card-a')), findsOneWidget);
    expect(find.text('代取包裹'), findsOneWidget);
    expect(find.text('东门驿站'), findsOneWidget);
    expect(find.textContaining('123456'), findsNothing);
    expect(find.textContaining('8-2-3018'), findsNothing);
    expect(find.textContaining('654321'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const ValueKey('pickup_card_card-b')));
    await tester.pump();
    await _pumpUntilFound(tester, find.text('接手代取'));
    for (var i = 0; i < 60 && detailGets < 1; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.text('社区团购'), findsWidgets);
    expect(find.text('货主 妈妈'), findsOneWidget);
    expect(detailGets, greaterThanOrEqualTo(1));

    await tester.tap(find.text('接手代取'));
    await tester.pump();
    await _pumpUntilFound(tester, find.textContaining('已为你刷新到最新状态'));
    for (var i = 0; i < 60 && detailGets < 2; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pump(const Duration(milliseconds: 200));

    expect(acceptPosts, 1);
    expect(detailGets, greaterThanOrEqualTo(2));
    expect(find.text('接手代取'), findsNothing);
    expect(find.text('已接手'), findsWidgets);
    expect(find.textContaining('妹妹'), findsWidgets);
    expect(postBodies.whereType<Map>().every((body) => body.keys.every((k) => k == 'expected_version')), isTrue);
    expect(tester.takeException(), isNull);

    // 让 http.Client 的空闲 Keep-Alive 计时器在测试结束前到期，避免测试框架报 pending timer。
    await tester.pump(const Duration(seconds: 20));
  });
}
