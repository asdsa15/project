// C 家庭代取闭环：快递详情“请家人代取”查活动代取卡（有卡直达 / 无卡带入当前包裹创建），
// 普通“发到家庭群”独立且不附码；创建成功但群消息失败时只重发同一引用；聊天关联条状态文案。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lifeos_app/features/pickup_cards/pickup_cards_models.dart';
import 'package:lifeos_app/pages/personal_extras_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/family_chat/chat_c4_models.dart';
import 'package:lifeos_app/widgets/family_chat/chat_linked_status_bar.dart';

const String _jsonType = 'application/json; charset=utf-8';

Map<String, dynamic> _cardJson({
  String status = 'open',
  bool isOwner = true,
  String? familyMessageId,
}) =>
    <String, dynamic>{
      'id': 'card-a',
      'owner_id': 'me',
      'owner_name': '我',
      'assignee_id': status == 'open' ? null : 'mom',
      'assignee_name': status == 'open' ? null : '妈妈',
      'title': '收纳盒',
      'station': '东门驿站',
      'pickup_by': '2030-01-02T12:00:00.000Z',
      'note': null,
      'status': status,
      'version': 1,
      'close_reason': null,
      'created_at': '2026-12-26T10:00:00.000Z',
      'updated_at': '2026-12-26T10:00:00.000Z',
      'accepted_at': null,
      'picked_up_at': null,
      'closed_at': null,
      'withdrawn_at': null,
      'expired_at': null,
      'is_owner': isOwner,
      'is_assignee': false,
      'can_accept': false,
      'can_feedback': false,
      'can_owner_act': status == 'open' ||
          status == 'accepted' ||
          status == 'picked_up',
      'can_urge': status == 'accepted',
      'reminders_for_me': <dynamic>[],
      'reminders': <dynamic>[],
      'owner_context': <String, dynamic>{
        'package_id': 'p1',
        'package_status': 'pickup',
        'package_exists': true,
        'logistics_state': 'pickup',
      },
      'owner_check_required': false,
      'family_message_id': familyMessageId,
    };

Future<void> _writeJson(
  HttpResponse response,
  Object body, {
  int status = 200,
}) async {
  response.statusCode = status;
  response.headers.set(HttpHeaders.contentTypeHeader, _jsonType);
  response.write(jsonEncode(body));
  await response.close();
}

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  int attempts = 80,
}) async {
  for (var i = 0; i < attempts; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await tester.pump(const Duration(milliseconds: 60));
    if (finder.evaluate().isNotEmpty) {
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      return;
    }
  }
  fail('等待界面元素超时: $finder');
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  int attempts = 80,
  String reason = '等待条件超时',
}) async {
  for (var i = 0; i < attempts; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
    await tester.pump(const Duration(milliseconds: 60));
    if (condition()) return;
  }
  fail(reason);
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump(const Duration(milliseconds: 200));
  await tester.tap(finder);
  await tester.pump();
}

class _PickupMock {
  _PickupMock(this.server);

  final HttpServer server;

  bool activeCard = false;
  String? familyMessageId;
  int shareFailsNext = 0;
  int activeGets = 0;
  int detailGets = 0;
  int previewPosts = 0;
  int createPosts = 0;
  int sharePosts = 0;
  int messageGets = 0;
  final List<Map<String, dynamic>> previewBodies = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> createBodies = <Map<String, dynamic>>[];
  final List<String> sharePaths = <String>[];
  final List<Map<String, dynamic>> messagePuts = <Map<String, dynamic>>[];

  void reset() {
    activeCard = false;
    familyMessageId = null;
    shareFailsNext = 0;
    activeGets = 0;
    detailGets = 0;
    previewPosts = 0;
    createPosts = 0;
    sharePosts = 0;
    messageGets = 0;
    previewBodies.clear();
    createBodies.clear();
    sharePaths.clear();
    messagePuts.clear();
  }

  Future<void> handle(HttpRequest request) async {
    final path = request.uri.path;
    final method = request.method;
    Map<String, dynamic>? body;
    if (method == 'POST' || method == 'PUT') {
      final text = await utf8.decoder.bind(request).join();
      if (text.trim().isNotEmpty) {
        body = (jsonDecode(text) as Map).cast<String, dynamic>();
      }
    }
    if (method == 'GET' && path == '/api/pickup-cards/active') {
      activeGets++;
      final pid = request.uri.queryParameters['package_id'];
      final visible = activeCard && pid == 'p1';
      await _writeJson(request.response, <String, dynamic>{
        'card': visible ? _cardJson(familyMessageId: familyMessageId) : null,
        'package_status': 'pickup',
        'server_time': '2026-12-26T10:06:00.000Z',
      });
      return;
    }
    if (method == 'GET' && path == '/api/pickup-cards/card-a') {
      detailGets++;
      await _writeJson(request.response, <String, dynamic>{
        'card': _cardJson(familyMessageId: familyMessageId),
        'seen_reminder_ids': <String>[],
        'server_time': '2026-12-26T10:06:00.000Z',
      });
      return;
    }
    if (method == 'POST' && path == '/api/pickup-cards/preview') {
      previewPosts++;
      previewBodies.add(body ?? <String, dynamic>{});
      await _writeJson(request.response, <String, dynamic>{
        'package_id': 'p1',
        'package_status': 'pickup',
        'title': '收纳盒',
        'station': '东门驿站',
        'note': null,
        'pickup_by': body?['pickup_by'] ?? '2030-01-02T12:00:00.000Z',
        'redacted': <String, dynamic>{
          'title': false,
          'station': true,
          'note': false,
        },
        'suggested_pickup_by': '2030-01-02T12:00:00.000Z',
        'can_create': !activeCard,
        'active_card': activeCard
            ? <String, dynamic>{
                'id': 'card-a',
                'status': 'open',
                'version': 1,
              }
            : null,
        'server_time': '2026-12-26T10:06:00.000Z',
      });
      return;
    }
    if (method == 'POST' && path == '/api/pickup-cards') {
      createPosts++;
      createBodies.add(body ?? <String, dynamic>{});
      if (activeCard) {
        await _writeJson(
          request.response,
          <String, dynamic>{
            'error': 'active_card_exists',
            'message': '这个包裹已有进行中的代取卡',
            'card': _cardJson(familyMessageId: familyMessageId),
          },
          status: 409,
        );
        return;
      }
      activeCard = true;
      familyMessageId = null;
      await _writeJson(request.response, <String, dynamic>{
        'card': _cardJson(familyMessageId: familyMessageId),
      });
      return;
    }
    if (method == 'POST' && path == '/api/pickup-cards/card-a/share') {
      sharePosts++;
      sharePaths.add(path);
      if (shareFailsNext > 0) {
        shareFailsNext--;
        await _writeJson(
          request.response,
          <String, dynamic>{
            'error': 'server_error',
            'message': '家庭群暂时不可用，请稍后再试',
          },
          status: 503,
        );
        return;
      }
      final created = familyMessageId == null;
      familyMessageId = 'msg-card-1';
      await _writeJson(request.response, <String, dynamic>{
        'card': _cardJson(familyMessageId: familyMessageId),
        'message': <String, dynamic>{
          'id': 'msg-card-1',
          'kind': 'pickup_card',
          'linked_entity_type': 'pickup_card',
          'linked_entity_id': 'card-a',
          'created_at': '2026-12-26T10:06:00.000Z',
        },
        'created': created,
      });
      return;
    }
    if (method == 'PUT' && path == '/api/messages') {
      messagePuts.add(body ?? <String, dynamic>{});
      final row = <String, dynamic>{
        ...?body,
        'owner_id': 'me',
        'author_name': '我',
        'created_at': '2026-12-26T10:07:00.000Z',
        'updated_at': '2026-12-26T10:07:00.000Z',
      };
      await _writeJson(request.response, <String, dynamic>{'row': row});
      return;
    }
    if (method == 'GET' && path == '/api/messages') {
      messageGets++;
      await _writeJson(request.response, <String, dynamic>{
        'rows': messagePuts
            .map((m) => <String, dynamic>{
                  ...m,
                  'owner_id': 'me',
                  'author_name': '我',
                  'created_at': '2026-12-26T10:07:00.000Z',
                })
            .toList(),
        'has_more': false,
      });
      return;
    }
    await _writeJson(
      request.response,
      <String, dynamic>{
        'error': 'not_found',
        'message': '测试服务器未实现: $method $path',
      },
      status: 404,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late _PickupMock mock;

  setUpAll(() async {
    HttpOverrides.global = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    mock = _PickupMock(server);
    server.listen((request) async {
      try {
        await mock.handle(request);
      } catch (_) {
        try {
          await _writeJson(
            request.response,
            <String, dynamic>{'error': 'mock_error', 'message': 'mock 内部错误'},
            status: 500,
          );
        } catch (_) {
          // 响应可能已关闭，忽略。
        }
      }
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    mock.reset();
  });

  AppState buildState() {
    final state = AppState();
    state.serverUrl = 'http://127.0.0.1:${server.port}';
    state.apiKey = 'test-key';
    state.currentMember = <String, dynamic>{'id': 'me', 'name': '我'};
    state.packages = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'p1',
        'owner_id': 'me',
        'title': '收纳盒',
        'status': 'pickup',
        'pickup_station': '东门驿站',
        'tracking_no': 'SF1234567890',
        'pickup_code': '123456',
        'phone_tail': '8888',
      },
    ];
    return state;
  }

  Future<void> pumpPage(WidgetTester tester, AppState state) async {
    await tester.runAsync(() async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3.0;
    });
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: PersonalExtrasPage(state: state, initialTab: 2),
    ));
    await _pumpUntilFound(
      tester,
      find.byKey(const ValueKey('package-pickup-card-p1')),
    );
  }

  group('家庭代取共享状态与聊天关联条文案', () {
    test('PickupCard 解析 family_message_id 并据此决定货主分享入口', () {
      final shared =
          PickupCard.fromJson(_cardJson(familyMessageId: 'msg-card-1'));
      expect(shared.familyMessageId, 'msg-card-1');
      expect(shared.sharedToFamilyChat, isTrue);
      expect(shared.showOwnerShare, isTrue);

      final unshared = PickupCard.fromJson(_cardJson());
      expect(unshared.familyMessageId, isNull);
      expect(unshared.sharedToFamilyChat, isFalse);
      expect(unshared.showOwnerShare, isTrue);

      final notOwner =
          PickupCard.fromJson(_cardJson(isOwner: false, familyMessageId: 'm'));
      expect(notOwner.showOwnerShare, isFalse);

      final closed = PickupCard.fromJson(
        _cardJson(status: 'closed', familyMessageId: 'msg-card-1'),
      );
      expect(closed.sharedToFamilyChat, isTrue);
      expect(closed.showOwnerShare, isFalse);

      final idle = PickupCard.fromJson(
        _cardJson(status: 'available', familyMessageId: 'm'),
      );
      expect(idle.showOwnerShare, isFalse);

      final parsed = PickupShareResult.fromJson(<String, dynamic>{
        'card': _cardJson(familyMessageId: 'msg-card-1'),
        'message': <String, dynamic>{'id': 'msg-card-1'},
        'created': true,
      });
      expect(parsed.card.sharedToFamilyChat, isTrue);
      expect(parsed.messageId, 'msg-card-1');
      expect(parsed.created, isTrue);
    });

    test('pickup_card 专用状态文案，其他关联类型保持原语义', () {
      expect(chatLinkedTypeLabel('pickup_card'), '家庭代取');
      expect(chatLinkedStatusLabel('open', linkedType: 'pickup_card'), '待接手');
      expect(
        chatLinkedStatusLabel('accepted', linkedType: 'pickup_card'),
        '已接手',
      );
      expect(
        chatLinkedStatusLabel('picked_up', linkedType: 'pickup_card'),
        '已取待确认',
      );
      expect(chatLinkedStatusLabel('closed', linkedType: 'pickup_card'), '已结束');
      expect(
        chatLinkedStatusLabel('withdrawn', linkedType: 'pickup_card'),
        '已撤回',
      );
      expect(
        chatLinkedStatusLabel('expired', linkedType: 'pickup_card'),
        '已过期',
      );
      expect(
        chatLinkedStatusLabel('unavailable', linkedType: 'pickup_card'),
        '关联已失效',
      );
      expect(
        chatLinkedTone('open', linkedType: 'pickup_card'),
        ChatLinkedTone.info,
      );
      expect(
        chatLinkedTone('picked_up', linkedType: 'pickup_card'),
        ChatLinkedTone.info,
      );
      expect(
        chatLinkedTone('closed', linkedType: 'pickup_card'),
        ChatLinkedTone.muted,
      );
      expect(
        chatLinkedTone('expired', linkedType: 'pickup_card'),
        ChatLinkedTone.muted,
      );

      // 其他关联类型沿用原有文案/色调。
      expect(chatLinkedStatusLabel('open'), '未完成');
      expect(chatLinkedStatusLabel('accepted'), '已接受');
      expect(chatLinkedStatusLabel('declined'), '已拒绝');
      expect(chatLinkedTypeLabel('todo'), '待办');
      expect(chatLinkedTone('declined'), ChatLinkedTone.danger);
    });

    testWidgets('聊天关联条渲染家庭代取状态', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: ChatLinkedStatusBar(
            messageId: 'm1',
            linkedEntityType: 'pickup_card',
            linkedEntityId: 'card-a',
            status: 'picked_up',
          ),
        ),
      ));
      expect(find.text('关联家庭代取 · 已取待确认'), findsOneWidget);
    });
  });

  group('快递包裹页“请家人代取 / 发到家庭群”', () {
    testWidgets('有卡直达：当前包裹已有活动代取卡时直接打开详情，不创建也不发普通群消息',
        (tester) async {
      mock.activeCard = true;
      mock.familyMessageId = 'msg-card-1';
      final state = buildState();
      await pumpPage(tester, state);

      expect(
        find.byKey(const ValueKey('package-share-family-p1')),
        findsOneWidget,
      );
      expect(find.text('请家人代取'), findsOneWidget);
      expect(find.text('附上取件码'), findsNothing);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('package-pickup-card-p1')),
      );
      await _pumpUntilFound(tester, find.text('重发同一引用到家庭群'));
      // 初值已能立即渲染；等详情 GET 回来收尾，避免留下 20s 请求超时定时器。
      await _pumpUntil(
        tester,
        () => mock.detailGets >= 1,
        reason: '打开详情后应拉取一次详情',
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(mock.activeGets, greaterThanOrEqualTo(1));
      expect(mock.createPosts, 0);
      expect(mock.sharePosts, 0);
      expect(mock.messagePuts, isEmpty);
      expect(find.text('确认共享内容'), findsNothing);
      expect(find.textContaining('附上取件码'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pump(const Duration(seconds: 20));
    });

    testWidgets('无卡创建：把当前包裹带入创建面板（不再选包裹），创建后自动发到家庭群',
        (tester) async {
      final state = buildState();
      await pumpPage(tester, state);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('package-pickup-card-p1')),
      );
      await _pumpUntilFound(tester, find.text('确认共享内容'));
      await _pumpUntil(
        tester,
        () => mock.previewPosts >= 1,
        reason: '打开创建面板后应立刻按带入的包裹请求预览',
      );
      expect(find.text('我的包裹'), findsNothing);
      expect(mock.activeGets, greaterThanOrEqualTo(1));
      expect(mock.previewPosts, greaterThanOrEqualTo(1));
      expect(mock.previewBodies.first['package_id'], 'p1');

      final submit = find.byKey(const ValueKey('pickup_create_submit'));
      await _pumpUntilFound(tester, submit);
      await _pumpUntil(
        tester,
        () => tester.widget<FilledButton>(submit).onPressed != null,
        reason: '预览返回后创建按钮应可用',
      );
      await tester.ensureVisible(submit);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(submit);
      await tester.pump();

      await _pumpUntilFound(
        tester,
        find.textContaining('已创建代取卡并发到家庭群'),
      );
      expect(mock.createPosts, 1);
      expect(mock.sharePosts, 1);
      expect(mock.createBodies.first['package_id'], 'p1');
      expect(
        mock.previewBodies.every((b) => b['package_id'] == 'p1'),
        isTrue,
      );
      expect(mock.familyMessageId, 'msg-card-1');
      expect(mock.messagePuts, isEmpty);
      expect(find.text('确认共享内容'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pump(const Duration(seconds: 20));
    });

    testWidgets('创建成功但发到家庭群失败：提示卡片已创建，只重发同一引用，不重复创建',
        (tester) async {
      mock.shareFailsNext = 1;
      final state = buildState();
      await pumpPage(tester, state);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('package-pickup-card-p1')),
      );
      final submit = find.byKey(const ValueKey('pickup_create_submit'));
      await _pumpUntilFound(tester, submit);
      await _pumpUntil(
        tester,
        () => tester.widget<FilledButton>(submit).onPressed != null,
        reason: '预览返回后创建按钮应可用',
      );
      await tester.ensureVisible(submit);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(submit);
      await tester.pump();

      await _pumpUntilFound(
        tester,
        find.textContaining('代取卡已创建，但发到家庭群没有成功'),
      );
      expect(mock.createPosts, 1);
      expect(mock.sharePosts, 1);
      expect(mock.familyMessageId, isNull);
      // 卡片已经创建：不能再出现“创建”按钮，只保留重发同一引用的入口。
      expect(submit, findsNothing);
      final resend = find.byKey(const ValueKey('pickup_create_resend'));
      expect(resend, findsOneWidget);

      await _tapVisible(tester, resend);
      await _pumpUntilFound(
        tester,
        find.textContaining('已创建代取卡并发到家庭群'),
      );
      expect(mock.createPosts, 1, reason: '重发不能重新创建卡片');
      expect(mock.sharePosts, 2);
      expect(mock.sharePaths.length, 2);
      expect(
        mock.sharePaths.every((p) => p == '/api/pickup-cards/card-a/share'),
        isTrue,
      );
      expect(mock.familyMessageId, 'msg-card-1');
      expect(mock.messagePuts, isEmpty);
      expect(tester.takeException(), isNull);

      await tester.pump(const Duration(seconds: 20));
    });

    testWidgets('普通发到家庭群：独立入口、无附码选项，群消息不含取件码/单号/手机号',
        (tester) async {
      final state = buildState();
      await pumpPage(tester, state);
      expect(find.text('附上取件码'), findsNothing);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('package-share-family-p1')),
      );
      await _pumpUntilFound(tester, find.byType(AlertDialog));
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(of: dialog, matching: find.text('发到家庭群')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: dialog,
          matching: find.text('谁方便帮我取一下快递？ 地点：东门驿站'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: dialog,
          matching: find.text('普通群消息，不带取件码。全体家庭成员可见。'),
        ),
        findsOneWidget,
      );
      expect(find.byType(CheckboxListTile), findsNothing);
      expect(find.byType(Checkbox), findsNothing);
      expect(
        find.descendant(of: dialog, matching: find.textContaining('123456')),
        findsNothing,
      );
      expect(
        find.descendant(of: dialog, matching: find.textContaining('SF1234567890')),
        findsNothing,
      );

      await tester.tap(find.text('确认发送'));
      await tester.pump();
      await _pumpUntil(
        tester,
        () => mock.messagePuts.isNotEmpty,
        reason: '确认后应发送一条普通群消息',
      );
      expect(mock.messagePuts.length, 1);
      final content = mock.messagePuts.first['content']?.toString() ?? '';
      expect(content, '谁方便帮我取一下快递？ 地点：东门驿站');
      expect(content.contains('123456'), isFalse);
      expect(content.contains('SF1234567890'), isFalse);
      expect(content.contains('8888'), isFalse);
      expect(mock.activeGets, 0);
      expect(mock.createPosts, 0);
      expect(mock.sharePosts, 0);

      await _pumpUntilFound(tester, find.text('已发到家庭群'));
      expect(tester.takeException(), isNull);
      // 发送成功会触发一轮消息增量刷新：等这次 GET 回来再收尾，避免留下超时定时器。
      await _pumpUntil(
        tester,
        () => mock.messageGets >= 1,
        reason: '发送成功后应刷新消息列表',
      );
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump(const Duration(milliseconds: 200));

      await tester.pump(const Duration(seconds: 20));
    });
  });
}
