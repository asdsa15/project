// v2.0 管理员公告 Flutter 回归测试（方案 §4.5.7 D）：
//  - AnnouncementService HTTP 契约 / 字段容错 / 离线缓存（维护公告离线可见）；
//  - AnnouncementBanner / AnnouncementBannerHost：横幅展示、置顶、关闭、详情弹窗、popup 只弹一次、message 不显示横幅；
//  - MessageCenterPage：未读标记、点开详情即已读、可关闭、空态；
//  - AdminService 公告 CRUD 端点 / 载荷。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/message_center_page.dart';
import 'package:lifeos_app/pages/today_page.dart';
import 'package:lifeos_app/services/admin_service.dart';
import 'package:lifeos_app/services/announcement_service.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/announcement_banner.dart';
import 'package:lifeos_app/widgets/home/home_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _jsonResp(Object body, [int status = 200]) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
    );

Map<String, dynamic> _ann({
  required String id,
  required String title,
  String body = '正文内容',
  String kind = 'info',
  String displayMode = 'banner',
  String targetScope = 'all',
  Object targetRolesJson = '[]',
  Object targetMemberIdsJson = '[]',
  Object dismissible = 1,
  Object pinned = 0,
  String? readAt,
  String? dismissedAt,
  Object? isRead,
  Object? isDismissed,
  int readCount = 0,
  String? startsAt,
  String? endsAt,
}) {
  return <String, dynamic>{
    'id': id,
    'title': title,
    'body': body,
    'kind': kind,
    'starts_at': startsAt,
    'ends_at': endsAt,
    'target_scope': targetScope,
    'target_roles_json': targetRolesJson,
    'target_member_ids_json': targetMemberIdsJson,
    'display_mode': displayMode,
    'dismissible': dismissible,
    'pinned': pinned,
    'created_by': 'm-admin',
    'created_at': '2026-12-21T10:00:00Z',
    'updated_at': '2026-12-21T10:00:00Z',
    'deleted_at': null,
    'read_at': readAt,
    'dismissed_at': dismissedAt,
    if (isRead != null) 'is_read': isRead,
    if (isDismissed != null) 'is_dismissed': isDismissed,
    'read_count': readCount,
  };
}

void _useSurface(WidgetTester tester, [Size size = const Size(400, 900)]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('Announcement 字段容错解析：坏枚举 / 0-1 布尔 / JSON 数组字符串 / 状态推断', () {
    final a = Announcement.fromJson(<String, dynamic>{
      'id': 'a1',
      'title': '  维护通知  ',
      'kind': 'weird',
      'display_mode': 'unknown',
      'target_scope': 'bad',
      'target_roles_json': '["admin"," member ","admin"]',
      'target_member_ids_json': 'not-json',
      'dismissible': '0',
      'pinned': 1,
      'read_at': '2026-12-21T10:00:00Z',
      'read_count': '5',
    });
    expect(a.id, 'a1');
    expect(a.title, '维护通知');
    expect(a.kind, 'info');
    expect(a.displayMode, 'banner');
    expect(a.targetScope, 'all');
    expect(a.targetRoles, <String>['admin', 'member']);
    expect(a.targetMemberIds, isEmpty);
    expect(a.dismissible, isFalse);
    expect(a.pinned, isTrue);
    expect(a.isRead, isTrue);
    expect(a.isDismissed, isFalse);
    expect(a.readCount, 5);

    final b = Announcement.fromJson(<String, dynamic>{
      'id': 'a2',
      'title': 't',
      'kind': 'maintenance',
      'display_mode': 'popup',
      'target_scope': 'members',
      'target_member_ids': <String>['m1'],
      'dismissed_at': '2026-12-21T11:00:00Z',
      'is_dismissed': true,
    });
    expect(b.isMaintenance, isTrue);
    expect(b.kindLabel, '维护');
    expect(b.displayModeLabel, '弹窗');
    expect(b.targetMemberIds, <String>['m1']);
    expect(b.isDismissed, isTrue);

    // 时间窗判断。
    final windowed = const Announcement(
      id: 'w',
      title: 'w',
      startsAt: '2026-12-20T00:00:00Z',
      endsAt: '2026-12-22T00:00:00Z',
    );
    expect(windowed.isActiveAt(DateTime.utc(2026, 12, 21)), isTrue);
    expect(windowed.isActiveAt(DateTime.utc(2026, 12, 19)), isFalse);
    expect(windowed.isActiveAt(DateTime.utc(2026, 12, 23)), isFalse);
  });

  test('AnnouncementService.fetchActive：请求 /api/announcements 带 X-API-Key，解析列表并缓存重要 / 维护公告', () async {
    final requests = <http.Request>[];
    final client = MockClient((req) async {
      requests.add(req);
      if (req.url.path == '/api/announcements') {
        return _jsonResp(<String, dynamic>{
          'announcements': <Map<String, dynamic>>[
            _ann(id: 'a1', title: '普通信息', kind: 'info'),
            _ann(id: 'a2', title: '维护公告', kind: 'maintenance', pinned: 1),
          ],
          'server_time': '2026-12-21T10:00:00Z',
        });
      }
      return _jsonResp(<String, dynamic>{'ok': true});
    });
    final svc = AnnouncementService(baseUrl: 'http://fake.local/', apiKey: 'secret-key', client: client);
    final list = await svc.fetchActive();
    expect(requests, hasLength(1));
    expect(requests.first.method, 'GET');
    expect(requests.first.url.path, '/api/announcements');
    expect(requests.first.headers['x-api-key'], 'secret-key');
    expect(list.map((a) => a.id).toList(), <String>['a1', 'a2']);

    final cached = await svc.loadCachedAnnouncements();
    expect(cached.map((a) => a.id).toList(), <String>['a2'], reason: '只缓存维护 / 重要公告');
    expect(cached.first.isMaintenance, isTrue);
  });

  testWidgets('横幅：展示置顶 + 关闭调用 dismiss；点击打开详情弹窗；不可关闭公告无关闭按钮', (tester) async {
    _useSurface(tester);
    final requests = <http.Request>[];
    final client = MockClient((req) async {
      requests.add(req);
      if (req.method == 'GET' && req.url.path == '/api/announcements') {
        return _jsonResp(<String, dynamic>{
          'announcements': <Map<String, dynamic>>[
            _ann(
              id: 'a1',
              title: '重要维护通知',
              body: '今晚 23:00 升级服务器',
              kind: 'maintenance',
              pinned: 1,
              dismissible: 1,
            ),
          ],
        });
      }
      return _jsonResp(<String, dynamic>{'ok': true});
    });
    final svc = AnnouncementService(baseUrl: 'http://fake.local', apiKey: 'k', client: client);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: AnnouncementBannerHost(service: svc)),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('announcement_banner_a1')), findsOneWidget);
    expect(find.text('重要维护通知'), findsWidgets);
    expect(find.text('置顶'), findsOneWidget);

    // 点击横幅 → 详情弹窗。
    await tester.tap(find.byKey(const ValueKey('announcement_banner_a1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('announcement_detail_dialog')), findsOneWidget);
    expect(find.text('今晚 23:00 升级服务器'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('announcement_detail_close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('announcement_detail_dialog')), findsNothing);
    expect(
      requests.any((r) => r.method == 'POST' && r.url.path == '/api/announcements/a1/read'),
      isTrue,
      reason: '打开详情应标记已读',
    );

    // 关闭横幅。
    await tester.tap(find.byKey(const ValueKey('announcement_banner_close_a1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('announcement_banner_a1')), findsNothing);
    expect(find.byKey(const ValueKey('announcement_banner_host_empty')), findsOneWidget);
    final dismissReq = requests.where((r) => r.method == 'POST' && r.url.path == '/api/announcements/a1/read').toList();
    expect(dismissReq, isNotEmpty);
    expect(dismissReq.last.body, contains('"dismissed":true'));

    // 不可关闭公告：无关闭按钮。
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: AnnouncementBanner(
          announcement: Announcement(id: 'c1', title: '强制通知', dismissible: false),
          onDismiss: _noop,
        ),
      ),
    ));
    await tester.pump();
    expect(find.byKey(const ValueKey('announcement_banner_c1')), findsOneWidget);
    expect(find.byKey(const ValueKey('announcement_banner_close_c1')), findsNothing);
  });

  testWidgets('离线缓存：维护公告拉取一次后断网仍能展示横幅，且 display_mode=message 不显示横幅', (tester) async {
    _useSurface(tester);
    var online = true;
    final client = MockClient((req) async {
      if (!online) throw http.ClientException('offline');
      if (req.url.path == '/api/announcements') {
        return _jsonResp(<String, dynamic>{
          'announcements': <Map<String, dynamic>>[
            _ann(
              id: 'm1',
              title: '服务器维护（缓存）',
              body: '离线也能看到',
              kind: 'maintenance',
              displayMode: 'banner',
            ),
            _ann(id: 'msg1', title: '仅消息中心公告', kind: 'info', displayMode: 'message'),
          ],
        });
      }
      return _jsonResp(<String, dynamic>{'ok': true});
    });
    final svc = AnnouncementService(baseUrl: 'http://fake.local', apiKey: 'k', client: client);

    // 首次在线拉取 → 写入缓存；message 模式不显示横幅，横幅为维护公告。
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: AnnouncementBannerHost(service: svc, enablePopup: false)),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('announcement_banner_m1')), findsOneWidget);
    expect(find.text('仅消息中心公告'), findsNothing);

    // 断网 + 全新宿主 / 服务实例（模拟重启）：仍展示缓存的维护公告。
    online = false;
    await tester.pumpWidget(const SizedBox());
    final svc2 = AnnouncementService(baseUrl: 'http://fake.local', apiKey: 'k', client: client);
    final cached = await svc2.fetchActive();
    expect(cached.map((a) => a.id), contains('m1'));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: AnnouncementBannerHost(service: svc2, enablePopup: false)),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('announcement_banner_m1')), findsOneWidget);
    expect(find.text('服务器维护（缓存）'), findsWidgets);
  });

  testWidgets('弹窗公告：首次展示一次详情弹窗并记住已弹，重复进入不再打扰', (tester) async {
    _useSurface(tester);
    final client = MockClient((req) async {
      if (req.url.path == '/api/announcements') {
        return _jsonResp(<String, dynamic>{
          'announcements': <Map<String, dynamic>>[
            _ann(
              id: 'p1',
              title: '首次弹窗公告',
              body: '只弹一次',
              kind: 'important',
              displayMode: 'popup',
            ),
          ],
        });
      }
      return _jsonResp(<String, dynamic>{'ok': true});
    });
    final svc = AnnouncementService(baseUrl: 'http://fake.local', apiKey: 'k', client: client);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: AnnouncementBannerHost(service: svc)),
    ));
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('announcement_detail_dialog')), findsOneWidget);
    expect(find.text('首次弹窗公告'), findsWidgets);
    expect(find.byKey(const ValueKey('announcement_banner_p1')), findsNothing, reason: 'popup 不显示顶部横幅');
    await tester.tap(find.byKey(const ValueKey('announcement_detail_close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('announcement_detail_dialog')), findsNothing);

    // 重新进入：已弹记录生效，不再弹出。
    await tester.pumpWidget(const SizedBox());
    final svc2 = AnnouncementService(baseUrl: 'http://fake.local', apiKey: 'k', client: client);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: AnnouncementBannerHost(service: svc2)),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('announcement_detail_dialog')), findsNothing);
    expect(await svc2.wasPopupShown('p1'), isTrue);
  });

  testWidgets('消息中心：未读 / 置顶 / 点开详情标记已读 / 可关闭 / 离线缓存可见', (tester) async {
    _useSurface(tester);
    final requests = <http.Request>[];
    final client = MockClient((req) async {
      requests.add(req);
      if (req.method == 'GET' && req.url.path == '/api/announcements') {
        return _jsonResp(<String, dynamic>{
          'announcements': <Map<String, dynamic>>[
            _ann(id: 'a1', title: '系统公告', body: '欢迎使用新版', kind: 'info'),
            _ann(
              id: 'a2',
              title: '维护通知',
              body: '今晚升级',
              kind: 'maintenance',
              pinned: 1,
              dismissible: 1,
            ),
          ],
        });
      }
      return _jsonResp(<String, dynamic>{'ok': true});
    });
    final svc = AnnouncementService(baseUrl: 'http://fake.local', apiKey: 'k', client: client);
    await tester.pumpWidget(MaterialApp(
      home: MessageCenterPage(state: AppState(), service: svc),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('message_center_list')), findsOneWidget);
    expect(find.byKey(const ValueKey('message_center_item_a1')), findsOneWidget);
    expect(find.byKey(const ValueKey('message_center_item_a2')), findsOneWidget);
    expect(find.byKey(const ValueKey('message_center_unread_a1')), findsOneWidget);
    expect(find.byKey(const ValueKey('message_center_unread_a2')), findsOneWidget);
    expect(find.text('置顶'), findsOneWidget);

    // 点开 a1 详情 → 关闭后未读标记消失，且上报已读。
    await tester.tap(find.byKey(const ValueKey('message_center_item_a1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('announcement_detail_dialog')), findsOneWidget);
    expect(find.text('欢迎使用新版'), findsWidgets);
    await tester.tap(find.byKey(const ValueKey('announcement_detail_close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('message_center_unread_a1')), findsNothing);
    final readReq = requests.where((r) => r.method == 'POST' && r.url.path == '/api/announcements/a1/read').toList();
    expect(readReq, hasLength(1));
    expect(readReq.first.body, isNot(contains('dismissed')));

    // 关闭 a2 → 显示已关闭并上报 dismissed=true。
    await tester.tap(find.byKey(const ValueKey('message_center_dismiss_a2')));
    await tester.pumpAndSettle();
    expect(find.textContaining('已关闭'), findsWidgets);
    final dismissReq = requests.where((r) => r.method == 'POST' && r.url.path == '/api/announcements/a2/read').toList();
    expect(dismissReq, hasLength(1));
    expect(dismissReq.first.body, contains('"dismissed":true'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('消息中心空态 + 缓存历史（离线仍可见维护公告）', (tester) async {
    _useSurface(tester);
    final onlineClient = MockClient((req) async {
      if (req.url.path == '/api/announcements') {
        return _jsonResp(<String, dynamic>{
          'announcements': <Map<String, dynamic>>[
            _ann(id: 'm9', title: '维护历史', kind: 'important', body: '重要公告正文'),
          ],
        });
      }
      return _jsonResp(<String, dynamic>{'ok': true});
    });
    final online = AnnouncementService(baseUrl: 'http://fake.local', apiKey: 'k', client: onlineClient);
    expect((await online.fetchActive()).single.id, 'm9');

    // 离线：使用失败客户端，消息中心仍能看到缓存的维护 / 重要公告。
    final offlineClient = MockClient((req) async => http.Response('', 500));
    final offline = AnnouncementService(baseUrl: 'http://fake.local', apiKey: 'k', client: offlineClient);
    await tester.pumpWidget(MaterialApp(
      home: MessageCenterPage(state: AppState(), service: offline),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('message_center_item_m9')), findsOneWidget);
    expect(find.text('维护历史'), findsOneWidget);
    expect(find.textContaining('重要公告正文'), findsOneWidget);

    // 空态（新缓存、无公告）。
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final emptySvc = AnnouncementService(
      baseUrl: 'http://fake.local',
      apiKey: 'k',
      client: MockClient((req) async => _jsonResp(<String, dynamic>{'announcements': <dynamic>[]})),
    );
    await tester.pumpWidget(MaterialApp(
      home: MessageCenterPage(state: AppState(), service: emptySvc),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('message_center_empty')), findsOneWidget);
    expect(find.text('暂无公告'), findsOneWidget);
  });

  testWidgets('TodayPage：公告加载失败静默且无公告时零高度，不影响首页渲染', (tester) async {
    _useSurface(tester, const Size(360, 800));
    final failing = AnnouncementService(
      baseUrl: 'http://fake.local',
      apiKey: 'k',
      client: MockClient((req) async => http.Response('', 500)),
    );
    final state = AppState()..sceneMode = 'student';
    state.currentMember = <String, dynamic>{'id': 'm1', 'name': '小明'};
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TodayPage(
          state: state,
          onOpenSettings: () {},
          onOpenFamily: () {},
          onOpenDrawer: () {},
          announcementService: failing,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(HomeView), findsOneWidget);
    expect(find.byKey(const ValueKey('announcement_banner_host_empty')), findsOneWidget);
  });

  test('AdminService 公告 CRUD 端点与载荷', () async {
    final requests = <http.Request>[];
    final client = MockClient((req) async {
      requests.add(req);
      final path = req.url.path;
      if (req.method == 'GET' && path == '/api/admin/announcements') {
        return _jsonResp(<String, dynamic>{
          'announcements': <Map<String, dynamic>>[
            _ann(id: 'a1', title: '已有公告', kind: 'maintenance', pinned: 1, readCount: 3),
          ],
        });
      }
      if (req.method == 'POST' && path == '/api/admin/announcements') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        return _jsonResp(<String, dynamic>{
          'ok': true,
          'announcement': _ann(
            id: 'a-new',
            title: body['title'].toString(),
            body: body['body'].toString(),
            kind: body['kind'].toString(),
            displayMode: body['display_mode'].toString(),
            targetScope: body['target_scope'].toString(),
            pinned: body['pinned'] == true ? 1 : 0,
            dismissible: body['dismissible'] == true ? 1 : 0,
          ),
        }, 201);
      }
      if (req.method == 'PATCH' && path == '/api/admin/announcements/a-new') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        return _jsonResp(<String, dynamic>{
          'ok': true,
          'announcement': _ann(id: 'a-new', title: body['title'].toString(), pinned: 1),
        });
      }
      if (req.method == 'DELETE' && path == '/api/admin/announcements/a-new') {
        return _jsonResp(<String, dynamic>{'ok': true, 'id': 'a-new'});
      }
      return _jsonResp(<String, dynamic>{'error': 'not_found', 'message': '公告不存在'}, 404);
    });
    final admin = AdminService(baseUrl: 'http://fake.local', apiKey: 'adm', client: client);

    final list = await admin.listAnnouncements();
    expect(list, hasLength(1));
    expect(list.first.title, '已有公告');
    expect(list.first.readCount, 3);
    expect(requests.last.headers['x-api-key'], 'adm');

    const draft = AnnouncementDraft(
      title: '周末维护',
      body: '凌晨升级',
      kind: 'maintenance',
      displayMode: 'popup',
      targetScope: 'role',
      targetRoles: <String>['admin'],
      pinned: true,
      dismissible: false,
    );
    final created = await admin.createAnnouncement(draft);
    expect(created.id, 'a-new');
    final createReq = requests.last;
    expect(createReq.method, 'POST');
    expect(createReq.url.path, '/api/admin/announcements');
    final sent = jsonDecode(createReq.body) as Map<String, dynamic>;
    expect(sent['title'], '周末维护');
    expect(sent['kind'], 'maintenance');
    expect(sent['display_mode'], 'popup');
    expect(sent['target_scope'], 'role');
    expect(sent['target_roles_json'], '["admin"]');
    expect(sent['target_member_ids_json'], '[]');
    expect(sent['pinned'], isTrue);
    expect(sent['dismissible'], isFalse);

    final updated = await admin.updateAnnouncement('a-new', draft.copyWith(title: '周末维护（改）'));
    expect(updated.title, '周末维护（改）');
    expect(requests.last.method, 'PATCH');
    expect(requests.last.url.path, '/api/admin/announcements/a-new');

    await admin.deleteAnnouncement('a-new');
    expect(requests.last.method, 'DELETE');
    expect(requests.last.url.path, '/api/admin/announcements/a-new');

    // 空标题客户端拦截。
    await expectLater(
      () => admin.createAnnouncement(const AnnouncementDraft(title: '   ')),
      throwsA(isA<AdminApiException>()),
    );
  });
}

void _noop() {}
