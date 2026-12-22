// v1.8.1 §2.4 管理员控制台回归测试：
//  - AdminService HTTP 契约（端点 / 载荷 / 合并 / 错误）；
//  - ProfilePage 角色门禁：普通成员无 admin_console_entry / LLM 路由管理员入口；管理员可见并可进入控制台；
//  - AdminConsolePage：总览 / 成员列表 / 配额对话框载荷 / 停用恢复 / 重置 Key / 新增成员 /
//    一键备份更新列表 / Tab2 入口跳转 LlmAdminPage / 加载与错误重试 / 非管理员只读占位；
//  - AppDrawer：管理员多「管理员控制台」快捷入口，普通成员不暴露任何管理员/运维入口。

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/admin_console_page.dart';
import 'package:lifeos_app/pages/llm_admin_page.dart';
import 'package:lifeos_app/pages/profile_page.dart';
import 'package:lifeos_app/services/admin_service.dart';
import 'package:lifeos_app/services/announcement_service.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/kitchen_feature_flag.dart';
import 'package:lifeos_app/widgets/app_drawer.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------------------
// Fake AppState
// ---------------------------------------------------------------------------

class _FakeState extends AppState {
  _FakeState({bool admin = true, String name = '管理员阿澈'}) {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'admin-key';
    currentMember = <String, dynamic>{
      'id': admin ? 'm-admin' : 'm-member',
      'name': name,
      'role': admin ? 'admin' : 'member',
    };
  }
}

// ---------------------------------------------------------------------------
// Fake AdminService（记录调用并维护可变内存数据）
// ---------------------------------------------------------------------------

class _FakeAdminService extends AdminService {
  _FakeAdminService() : super(baseUrl: 'http://fake.local', apiKey: 'k');

  AdminOverview overview = const AdminOverview(
    membersTotal: 3,
    membersActive: 2,
    membersOnline: 2,
    dbSizeBytes: 512 * 1024,
    uploadsSizeBytes: 3 * 1024 * 1024,
    aiTokens7d: 123456,
    lastBackup: AdminBackup(
      name: 'lifeos-2026-12-20.db',
      createdAt: '2026-12-20T03:00:00Z',
      sizeBytes: 1536 * 1024,
      verified: true,
    ),
    version: '1.9.0',
  );

  List<AdminMember> members = <AdminMember>[
    const AdminMember(
      id: 'm-admin',
      name: '管理员阿澈',
      role: 'admin',
      isActive: true,
      isOnline: true,
      lastSeenAt: '2026-12-21T09:30:00Z',
    ),
    const AdminMember(
      id: 'm2',
      name: '小满',
      role: 'member',
      isActive: true,
      isOnline: true,
      lastSeenAt: '2026-12-21T09:28:00Z',
    ),
    const AdminMember(
      id: 'm3',
      name: '爸爸',
      role: 'member',
      isActive: false,
    ),
  ];

  List<AdminBackup> backups = <AdminBackup>[
    const AdminBackup(
      name: 'lifeos-2026-12-20.db',
      createdAt: '2026-12-20T03:00:00Z',
      sizeBytes: 1536 * 1024,
      verified: true,
    ),
  ];

  int overviewCalls = 0;
  int membersCalls = 0;
  int backupListCalls = 0;
  bool failAll = false;
  String failMessage = '服务器暂时不可用，请稍后重试';
  Completer<void>? overviewGate;

  List<Announcement> announcements = <Announcement>[];
  bool failAnnouncements = false;
  final List<Map<String, dynamic>> announcementCreateCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> announcementUpdateCalls = <Map<String, dynamic>>[];
  final List<String> announcementDeleteCalls = <String>[];

  final List<Map<String, dynamic>> createCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> toggleCalls = <Map<String, dynamic>>[];
  final List<String> rotateCalls = <String>[];
  final List<Map<String, dynamic>> setQuotaCalls = <Map<String, dynamic>>[];
  int triggerBackupCalls = 0;

  @override
  Future<AdminOverview> getOverview() async {
    overviewCalls++;
    final gate = overviewGate;
    if (gate != null) await gate.future;
    if (failAll) throw AdminApiException(500, failMessage);
    return overview;
  }

  @override
  Future<List<AdminMember>> listMembers() async {
    membersCalls++;
    if (failAll) throw AdminApiException(500, failMessage);
    return List<AdminMember>.of(members);
  }

  @override
  Future<List<AdminBackup>> listBackups() async {
    backupListCalls++;
    if (failAll) throw AdminApiException(500, failMessage);
    return List<AdminBackup>.of(backups);
  }

  @override
  Future<List<Announcement>> listAnnouncements({bool includeDeleted = false}) async {
    if (failAnnouncements) throw AdminApiException(500, '公告加载失败');
    return List<Announcement>.of(announcements);
  }

  Announcement _fromDraft(String id, AnnouncementDraft draft, {int readCount = 0}) {
    return Announcement(
      id: id,
      title: draft.title.trim(),
      body: draft.body,
      kind: draft.kind,
      startsAt: draft.startsAt,
      endsAt: draft.endsAt,
      targetScope: draft.targetScope,
      targetRoles: draft.targetRoles,
      targetMemberIds: draft.targetMemberIds,
      displayMode: draft.displayMode,
      dismissible: draft.dismissible,
      pinned: draft.pinned,
      createdAt: '2026-12-21T12:00:00Z',
      updatedAt: '2026-12-21T12:00:00Z',
      readCount: readCount,
    );
  }

  @override
  Future<Announcement> createAnnouncement(AnnouncementDraft draft) async {
    announcementCreateCalls.add(draft.toJson());
    final created = _fromDraft('ann-${announcements.length + 1}', draft);
    announcements = <Announcement>[created, ...announcements];
    return created;
  }

  @override
  Future<Announcement> updateAnnouncement(String id, AnnouncementDraft draft) async {
    announcementUpdateCalls.add(<String, dynamic>{'id': id, ...draft.toJson()});
    final idx = announcements.indexWhere((a) => a.id == id);
    if (idx < 0) throw AdminApiException(404, '公告不存在');
    final updated = _fromDraft(id, draft, readCount: announcements[idx].readCount);
    announcements = <Announcement>[
      for (final a in announcements) a.id == id ? updated : a,
    ];
    return updated;
  }

  @override
  Future<void> deleteAnnouncement(String id) async {
    announcementDeleteCalls.add(id);
    announcements = announcements.where((a) => a.id != id).toList();
  }

  @override
  Future<AdminCreatedMember> createMember({required String name, String role = 'member'}) async {
    createCalls.add(<String, dynamic>{'name': name, 'role': role});
    final id = 'm-${members.length + 1}';
    members = <AdminMember>[
      ...members,
      AdminMember(id: id, name: name, role: role, isActive: true),
    ];
    return AdminCreatedMember(
      id: id,
      name: name,
      role: role,
      apiKey: 'sk-created-$id-9f8e7d',
      warning: '此 Key 仅显示一次，请立即保存',
    );
  }

  @override
  Future<bool> toggleMember(String id, {bool? active}) async {
    final idx = members.indexWhere((m) => m.id == id);
    if (idx < 0) throw AdminApiException(404, '成员不存在');
    final next = active ?? !members[idx].isActive;
    toggleCalls.add(<String, dynamic>{'id': id, 'active': active, 'next': next});
    members = <AdminMember>[
      for (final m in members) m.id == id ? m.copyWith(isActive: next) : m,
    ];
    return next;
  }

  @override
  Future<AdminRotatedKey> rotateKey(String id) async {
    rotateCalls.add(id);
    return AdminRotatedKey(
      id: id,
      apiKey: 'sk-rotated-$id-abc123',
      rotatedAt: '2026-12-21T10:00:00Z',
      warning: '旧 Key 已立即失效，请将新 Key 发给对应成员',
    );
  }

  @override
  Future<AdminQuota> setQuota(
    String id, {
    num? windowTokenLimit,
    bool clearWindowLimit = false,
    bool? allowByok,
  }) async {
    setQuotaCalls.add(<String, dynamic>{
      'id': id,
      'windowTokenLimit': windowTokenLimit,
      'clearWindowLimit': clearWindowLimit,
      'allowByok': allowByok,
    });
    final idx = members.indexWhere((m) => m.id == id);
    if (idx < 0) throw AdminApiException(404, '成员不存在');
    final limit = clearWindowLimit ? null : (windowTokenLimit ?? members[idx].windowTokenLimit);
    final allow = allowByok ?? members[idx].allowByok ?? true;
    members = <AdminMember>[
      for (final m in members)
        m.id == id ? m.withQuota(windowTokenLimit: limit, allowByok: allow) : m,
    ];
    return AdminQuota(memberId: id, windowTokenLimit: limit, allowByok: allow);
  }

  @override
  Future<AdminBackup> triggerBackup() async {
    triggerBackupCalls++;
    if (failAll) throw AdminApiException(500, failMessage);
    final b = AdminBackup(
      name: 'lifeos-2026-12-21.db',
      createdAt: '2026-12-21T12:00:00Z',
      sizeBytes: 2 * 1024 * 1024,
      verified: true,
    );
    backups = <AdminBackup>[b, ...backups];
    overview = overview.copyWith(lastBackup: b);
    return b;
  }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// 构造 UTF-8 JSON 响应（默认 latin1 编码无法承载中文）。
http.Response _resp(String body, int status) => http.Response.bytes(
      utf8.encode(body),
      status,
      headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
    );

void _useSurface(WidgetTester tester, [Size size = const Size(420, 900)]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Future<void> _pumpConsole(
  WidgetTester tester,
  AppState state,
  AdminService service,
) async {
  await tester.pumpWidget(MaterialApp(
    home: AdminConsolePage(state: state, service: service),
  ));
  await tester.pumpAndSettle();
}

Future<void> _switchTab(WidgetTester tester, String tabKey) async {
  await tester.tap(find.byKey(ValueKey(tabKey)));
  await tester.pumpAndSettle();
}

Future<void> _pumpDrawer(WidgetTester tester, AppState state) async {
  final flag = KitchenFeatureFlag(store: MemoryKitchenFlagStore());
  await flag.ensureLoaded();
  addTearDown(flag.dispose);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      drawer: AppDrawer(
        state: state,
        onOpenSettings: () {},
        onToggleTheme: () {},
        kitchenFlag: flag,
      ),
      body: Builder(
        builder: (ctx) => Center(
          child: ElevatedButton(
            key: const ValueKey('open_drawer'),
            onPressed: () => Scaffold.of(ctx).openDrawer(),
            child: const Text('打开侧栏'),
          ),
        ),
      ),
    ),
  ));
  await tester.tap(find.byKey(const ValueKey('open_drawer')));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  // -------------------------------------------------------------------------
  // AdminService HTTP 契约
  // -------------------------------------------------------------------------
  group('AdminService HTTP 契约', () {
    test('overview / members 合并 / quota / toggle / rotate / backup 端点与载荷', () async {
      final requests = <http.Request>[];
      final client = MockClient((req) async {
        requests.add(req);
        final path = req.url.path;
        if (path == '/api/admin/overview' && req.method == 'GET') {
          return _resp(
            jsonEncode(<String, dynamic>{
              'members': {'total': 3, 'active': 2, 'online': 1},
              'db_size_bytes': 1048576,
              'uploads_size_bytes': 2048,
              'ai_tokens_7d': 4321,
              'last_backup': {
                'at': '2026-12-20T03:00:00Z',
                'verified': true,
                'ok': true,
              },
              'version': '1.9.0',
            }),
            200,
          );
        }
        if (path == '/api/members' && req.method == 'GET') {
          return _resp(
            jsonEncode(<String, dynamic>{
              'members': [
                {
                  'id': 'm2',
                  'name': '小满',
                  'role': 'member',
                  'joined_at': '2026-01-01T00:00:00Z',
                  'is_active': 1,
                  'created_at': '2026-01-01T00:00:00Z',
                  'updated_at': '2026-01-02T00:00:00Z',
                },
                {
                  'id': 'm3',
                  'name': '爸爸',
                  'role': 'member',
                  'joined_at': '2026-01-03T00:00:00Z',
                  'is_active': 0,
                },
              ],
            }),
            200,
          );
        }
        if (path == '/api/family/members' && req.method == 'GET') {
          return _resp(
            jsonEncode(<String, dynamic>{
              'members': [
                {
                  'id': 'm2',
                  'name': '小满',
                  'role': 'member',
                  'last_seen_at': '2026-12-21T09:00:00Z',
                  'is_online': true,
                },
              ],
            }),
            200,
          );
        }
        if (path == '/api/members' && req.method == 'POST') {
          return _resp(
            jsonEncode(<String, dynamic>{
              'id': 'm9',
              'name': '奶奶',
              'role': 'member',
              'api_key': 'sk-new-key',
              'warning': '此 Key 仅显示一次，请立即保存',
            }),
            201,
          );
        }
        if (path == '/api/admin/members/m2/toggle' && req.method == 'POST') {
          return _resp(
            jsonEncode(<String, dynamic>{'ok': true, 'id': 'm2', 'is_active': false, 'active': false}),
            200,
          );
        }
        if (path == '/api/admin/members/m2/rotate-key' && req.method == 'POST') {
          return _resp(
            jsonEncode(<String, dynamic>{
              'id': 'm2',
              'api_key': 'sk-rotated',
              'rotated_at': '2026-12-21T10:00:00Z',
              'warning': '旧 Key 已立即失效',
            }),
            200,
          );
        }
        if (path == '/api/admin/members/m2/quota' && req.method == 'PUT') {
          return _resp(
            jsonEncode(<String, dynamic>{
              'ok': true,
              'member_id': 'm2',
              'window_token_limit': 5000,
              'allow_byok': false,
            }),
            200,
          );
        }
        if (path == '/api/admin/backup/trigger' && req.method == 'POST') {
          return _resp(
            jsonEncode(<String, dynamic>{
              'ok': true,
              'backup': {
                'name': 'lifeos-2026-12-21.db',
                'at': '2026-12-21T12:00:00Z',
                'size_bytes': 2048,
                'verified': true,
              },
            }),
            200,
          );
        }
        if (path == '/api/admin/backups' && req.method == 'GET') {
          return _resp(
            jsonEncode(<String, dynamic>{
              'backups': [
                {
                  'name': 'lifeos-2026-12-20.db',
                  'created_at': '2026-12-20T03:00:00Z',
                  'size_bytes': 4096,
                  'verified': true,
                },
              ],
            }),
            200,
          );
        }
        return _resp('not found', 404);
      });

      final svc = AdminService(
        baseUrl: 'http://fake.local/',
        apiKey: 'k-admin',
        client: client,
      );

      // overview
      final overview = await svc.getOverview();
      expect(overview.membersTotal, 3);
      expect(overview.membersActive, 2);
      expect(overview.membersOnline, 1);
      expect(overview.dbSizeBytes, 1048576);
      expect(overview.uploadsSizeBytes, 2048);
      expect(overview.aiTokens7d, 4321);
      expect(overview.lastBackup?.createdAt, '2026-12-20T03:00:00Z');
      expect(overview.lastBackup?.verified, isTrue);
      expect(overview.version, '1.9.0');
      expect(requests.first.url.toString(), 'http://fake.local/api/admin/overview');
      expect(requests.first.headers['x-api-key'], 'k-admin');

      // members 合并：/api/members 的 is_active + /api/family/members 的在线/最近活跃
      requests.clear();
      final members = await svc.listMembers();
      expect(requests.map((r) => r.url.path).toList(), ['/api/members', '/api/family/members']);
      expect(members, hasLength(2));
      expect(members[0].id, 'm2');
      expect(members[0].isActive, isTrue);
      expect(members[0].isOnline, isTrue);
      expect(members[0].lastSeenAt, '2026-12-21T09:00:00Z');
      expect(members[1].id, 'm3');
      expect(members[1].isActive, isFalse);
      expect(members[1].isOnline, isFalse);

      // create member
      requests.clear();
      final created = await svc.createMember(name: ' 奶奶 ', role: 'member');
      expect(created.id, 'm9');
      expect(created.apiKey, 'sk-new-key');
      expect(requests.single.method, 'POST');
      expect(requests.single.url.path, '/api/members');
      expect(jsonDecode(requests.single.body), {'name': '奶奶', 'role': 'member'});

      // toggle
      requests.clear();
      final active = await svc.toggleMember('m2', active: false);
      expect(active, isFalse);
      expect(requests.single.url.path, '/api/admin/members/m2/toggle');
      expect(jsonDecode(requests.single.body), {'active': false});

      // rotate
      requests.clear();
      final rotated = await svc.rotateKey('m2');
      expect(rotated.apiKey, 'sk-rotated');
      expect(requests.single.url.path, '/api/admin/members/m2/rotate-key');

      // quota
      requests.clear();
      final quota = await svc.setQuota('m2', windowTokenLimit: 5000, allowByok: false);
      expect(quota.windowTokenLimit, 5000);
      expect(quota.allowByok, isFalse);
      expect(requests.single.method, 'PUT');
      expect(requests.single.url.path, '/api/admin/members/m2/quota');
      expect(jsonDecode(requests.single.body), {'window_token_limit': 5000, 'allow_byok': false});

      // quota clear
      requests.clear();
      await svc.setQuota('m2', clearWindowLimit: true, allowByok: true);
      expect(jsonDecode(requests.single.body), {'window_token_limit': null, 'allow_byok': true});

      // trigger backup
      requests.clear();
      final backup = await svc.triggerBackup();
      expect(backup.name, 'lifeos-2026-12-21.db');
      expect(backup.createdAt, '2026-12-21T12:00:00Z');
      expect(backup.sizeBytes, 2048);
      expect(backup.verified, isTrue);
      expect(requests.single.url.path, '/api/admin/backup/trigger');

      // list backups
      final backups = await svc.listBackups();
      expect(backups.single.name, 'lifeos-2026-12-20.db');
      expect(backups.single.verified, isTrue);
    });

    test('非 2xx 抛 AdminApiException；未配置服务器不发起请求并给出可读提示', () async {
      final client = MockClient((req) async {
        return _resp(
          jsonEncode(<String, dynamic>{'error': 'forbidden', 'message': '仅管理员可查看成员列表'}),
          403,
        );
      });
      final svc = AdminService(baseUrl: 'http://fake.local', apiKey: 'k', client: client);
      await expectLater(
        svc.listMembers(),
        throwsA(isA<AdminApiException>()
            .having((e) => e.statusCode, 'statusCode', 403)
            .having((e) => e.message, 'message', '仅管理员可查看成员列表')),
      );

      var called = 0;
      final guardClient = MockClient((req) async {
        called++;
        return _resp('{}', 200);
      });
      final noCfg = AdminService(
        client: guardClient,
        configLoader: () async => null,
      );
      await expectLater(
        noCfg.getOverview(),
        throwsA(isA<AdminApiException>()
            .having((e) => e.statusCode, 'statusCode', 0)
            .having((e) => e.message, 'message', contains('尚未连接服务器'))),
      );
      expect(called, 0);
    });

    test('展示帮助函数：字节体积 / 千分位 / 时间', () {
      expect(formatAdminBytes(512), '512 B');
      expect(formatAdminBytes(512 * 1024), '512.0 KB');
      expect(formatAdminBytes(2 * 1024 * 1024), '2.0 MB');
      expect(formatAdminBytes(3 * 1024 * 1024 * 1024), '3.00 GB');
      expect(formatAdminBytes(null), '—');
      expect(formatAdminCount(123456), '123,456');
      expect(formatAdminCount(999), '999');
      expect(formatAdminTime(null), '—');
      expect(formatAdminTime('2026-12-21T12:00:00Z'), isNotEmpty);
    });
  });

  // -------------------------------------------------------------------------
  // ProfilePage 角色门禁
  // -------------------------------------------------------------------------
  group('ProfilePage 角色门禁', () {
    testWidgets('普通成员：没有管理员控制台入口，也没有 LLM 路由管理员入口', (tester) async {
      _useSurface(tester);
      await tester.pumpWidget(MaterialApp(home: ProfilePage(state: _FakeState(admin: false))));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('admin_console_entry')), findsNothing);
      expect(find.text('管理员控制台'), findsNothing);

      final aiRow = find.byKey(const ValueKey('profile_v18_ai_row'));
      await tester.ensureVisible(aiRow);
      await tester.pumpAndSettle();
      await tester.tap(aiRow);
      await tester.pumpAndSettle();
      expect(find.text('AI 助手与记忆'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_llm_admin')), findsNothing);
      expect(find.text('LLM 路由与管理员面板'), findsNothing);
      expect(find.text('管理员'), findsNothing);
    });

    testWidgets('管理员：显示管理员控制台入口，点击直接进入 AdminConsolePage', (tester) async {
      _useSurface(tester);
      await tester.pumpWidget(MaterialApp(home: ProfilePage(state: _FakeState())));
      await tester.pumpAndSettle();

      final entry = find.byKey(const ValueKey('admin_console_entry'));
      expect(entry, findsOneWidget);
      expect(find.text('管理员控制台'), findsOneWidget);
      expect(find.textContaining('成员 · AI · 运维'), findsOneWidget);

      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(find.byType(AdminConsolePage), findsOneWidget);
      expect(find.text('仅管理员可访问'), findsNothing);
    });

    testWidgets('管理员：宿主注入 onOpenAdminConsole 回调时优先走回调', (tester) async {
      _useSurface(tester);
      var opened = 0;
      await tester.pumpWidget(MaterialApp(
        home: ProfilePage(
          state: _FakeState(),
          onOpenAdminConsole: () => opened++,
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin_console_entry')));
      await tester.pumpAndSettle();
      expect(opened, 1);
      expect(find.byType(AdminConsolePage), findsNothing);
    });
  });

  // -------------------------------------------------------------------------
  // AdminConsolePage
  // -------------------------------------------------------------------------
  group('AdminConsolePage 成员与密钥', () {
    testWidgets('渲染总览摘要与成员列表（在线点 / 角色徽标 / 最近活跃 / 已停用）', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      await _pumpConsole(tester, _FakeState(), fake);

      expect(find.text('管理员控制台'), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-tab-members')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-tab-ai')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-tab-backup')), findsOneWidget);

      // 总览摘要。
      expect(
        tester.widget<Text>(
          find.descendant(
            of: find.byKey(const ValueKey('admin-summary-members')),
            matching: find.byType(Text),
          ),
        ).data,
        '成员 3',
      );
      expect(
        tester.widget<Text>(
          find.descendant(
            of: find.byKey(const ValueKey('admin-summary-online')),
            matching: find.byType(Text),
          ),
        ).data,
        '在线 2',
      );

      // 成员列表。
      expect(find.byKey(const ValueKey('admin-member-m-admin')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-member-m2')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-member-m3')), findsOneWidget);
      expect(find.text('管理员阿澈'), findsOneWidget);
      expect(find.text('小满'), findsOneWidget);
      expect(find.text('爸爸'), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-member-role-m-admin'))).data,
        '管理员',
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-member-role-m2'))).data,
        '成员',
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-member-presence-m2'))).data,
        '在线',
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-member-presence-m3'))).data,
        '已停用',
      );
      // m3 已停用 → 按钮为「恢复」；m2 启用 → 按钮为「停用」。
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('admin-toggle-m3')),
          matching: find.text('恢复'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('admin-toggle-m2')),
          matching: find.text('停用'),
        ),
        findsOneWidget,
      );
      // 没有动作被意外触发。
      expect(fake.toggleCalls, isEmpty);
      expect(fake.rotateCalls, isEmpty);
      expect(fake.setQuotaCalls, isEmpty);
    });

    testWidgets('停用 / 恢复：发送 active 布尔并刷新成员状态', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      await _pumpConsole(tester, _FakeState(), fake);

      await tester.tap(find.byKey(const ValueKey('admin-toggle-m2')));
      await tester.pumpAndSettle();
      expect(fake.toggleCalls, hasLength(1));
      expect(fake.toggleCalls.first['id'], 'm2');
      expect(fake.toggleCalls.first['active'], isFalse);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-member-presence-m2'))).data,
        '已停用',
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('admin-toggle-m2')),
          matching: find.text('恢复'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('已停用「小满」'), findsOneWidget);

      // 恢复。
      await tester.tap(find.byKey(const ValueKey('admin-toggle-m2')));
      await tester.pumpAndSettle();
      expect(fake.toggleCalls, hasLength(2));
      expect(fake.toggleCalls.last['active'], isTrue);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-member-presence-m2'))).data,
        '在线',
      );
      expect(find.textContaining('已恢复「小满」'), findsOneWidget);
    });

    testWidgets('配额设置：发送 window_token_limit 与 allow_byok；清空限额发送 null', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      await _pumpConsole(tester, _FakeState(), fake);

      // 打开配额对话框：默认空限额 + 允许 BYOK。
      await tester.tap(find.byKey(const ValueKey('admin-quota-m2')));
      await tester.pumpAndSettle();
      expect(find.text('配额设置 · 小满'), findsOneWidget);
      final limitField = find.byKey(const ValueKey('admin-quota-limit-field'));
      expect(tester.widget<TextField>(limitField).controller?.text, '');
      expect(
        tester.widget<SwitchListTile>(find.byKey(const ValueKey('admin-quota-byok-switch'))).value,
        isTrue,
      );

      // 输入 5000，关闭 BYOK。
      await tester.enterText(limitField, '5000');
      await tester.tap(find.byKey(const ValueKey('admin-quota-byok-switch')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-quota-save')));
      await tester.pumpAndSettle();

      expect(fake.setQuotaCalls, hasLength(1));
      expect(fake.setQuotaCalls.first, {
        'id': 'm2',
        'windowTokenLimit': 5000,
        'clearWindowLimit': false,
        'allowByok': false,
      });
      expect(find.textContaining('已保存「小满」的配额设置'), findsOneWidget);
      final quotaText =
          tester.widget<Text>(find.byKey(const ValueKey('admin-member-quota-m2'))).data ?? '';
      expect(quotaText, contains('5,000'));
      expect(quotaText, contains('禁止 BYOK'));

      // 再次打开：回显上次保存的 5000 / 禁止 BYOK；清空限额 → 发送 null 并恢复 BYOK。
      await tester.tap(find.byKey(const ValueKey('admin-quota-m2')));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(limitField).controller?.text, '5000');
      expect(
        tester.widget<SwitchListTile>(find.byKey(const ValueKey('admin-quota-byok-switch'))).value,
        isFalse,
      );
      await tester.enterText(limitField, '');
      await tester.tap(find.byKey(const ValueKey('admin-quota-byok-switch')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-quota-save')));
      await tester.pumpAndSettle();

      expect(fake.setQuotaCalls, hasLength(2));
      expect(fake.setQuotaCalls.last, {
        'id': 'm2',
        'windowTokenLimit': null,
        'clearWindowLimit': true,
        'allowByok': true,
      });
      final cleared = tester.widget<Text>(find.byKey(const ValueKey('admin-member-quota-m2'))).data ?? '';
      expect(cleared, contains('不限'));
      expect(cleared, contains('允许 BYOK'));
    });

    testWidgets('配额设置：非法输入不提交也不关闭对话框', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      await _pumpConsole(tester, _FakeState(), fake);

      await tester.tap(find.byKey(const ValueKey('admin-quota-m2')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('admin-quota-limit-field')), '0');
      await tester.tap(find.byKey(const ValueKey('admin-quota-save')));
      await tester.pumpAndSettle();

      expect(find.text('请输入正整数，留空表示不限'), findsOneWidget);
      expect(find.text('配额设置 · 小满'), findsOneWidget);
      expect(fake.setQuotaCalls, isEmpty);

      await tester.tap(find.byKey(const ValueKey('admin-quota-cancel')));
      await tester.pumpAndSettle();
      expect(find.text('配额设置 · 小满'), findsNothing);
      expect(fake.setQuotaCalls, isEmpty);
    });

    testWidgets('重置 Key：确认对话框 → 显示新 Key 与一键复制', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      await _pumpConsole(tester, _FakeState(), fake);

      await tester.tap(find.byKey(const ValueKey('admin-rotate-m2')));
      await tester.pumpAndSettle();
      expect(find.text('重置 API Key'), findsOneWidget);
      expect(find.textContaining('旧 Key 将立即失效'), findsOneWidget);
      expect(fake.rotateCalls, isEmpty, reason: '确认前不得调用接口');

      // 取消：不调用。
      await tester.tap(find.byKey(const ValueKey('admin-rotate-cancel')));
      await tester.pumpAndSettle();
      expect(fake.rotateCalls, isEmpty);

      // 再次打开并确认。
      await tester.tap(find.byKey(const ValueKey('admin-rotate-m2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-rotate-confirm')));
      await tester.pumpAndSettle();

      expect(fake.rotateCalls, ['m2']);
      expect(find.byKey(const ValueKey('admin-key-dialog')), findsOneWidget);
      expect(find.text('已重置 API Key'), findsOneWidget);
      expect(find.textContaining('sk-rotated-m2-abc123'), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-key-copy')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('admin-key-dialog')),
          matching: find.textContaining('仅显示一次'),
        ),
        findsNothing,
      );
      expect(find.textContaining('旧 Key 已立即失效'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('admin-key-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('admin-key-dialog')), findsNothing);
    });

    testWidgets('新增成员：名称 + 角色 → 显示一次性 API Key 并刷新列表', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      await _pumpConsole(tester, _FakeState(), fake);

      await tester.tap(find.byKey(const ValueKey('admin-add-member')));
      await tester.pumpAndSettle();
      expect(find.text('新增家庭成员'), findsOneWidget);

      // 空名称不提交。
      await tester.tap(find.byKey(const ValueKey('admin-add-member-submit')));
      await tester.pumpAndSettle();
      expect(find.text('请填写成员称呼'), findsOneWidget);
      expect(fake.createCalls, isEmpty);

      await tester.enterText(find.byKey(const ValueKey('admin-add-member-name')), '奶奶');
      await tester.tap(find.byKey(const ValueKey('admin-add-member-role-member')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-add-member-submit')));
      await tester.pumpAndSettle();

      expect(fake.createCalls, [
        {'name': '奶奶', 'role': 'member'},
      ]);
      expect(find.byKey(const ValueKey('admin-key-dialog')), findsOneWidget);
      expect(find.text('新成员已创建'), findsOneWidget);
      expect(find.textContaining('sk-created-m-4-9f8e7d'), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-key-copy')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('admin-key-close')));
      await tester.pumpAndSettle();
      // 刷新后列表里出现新成员。
      expect(find.text('奶奶'), findsOneWidget);

      // 选择管理员角色再建一个。
      await tester.tap(find.byKey(const ValueKey('admin-add-member')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('admin-add-member-name')), '外公');
      await tester.tap(find.byKey(const ValueKey('admin-add-member-role-admin')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-add-member-submit')));
      await tester.pumpAndSettle();
      expect(fake.createCalls.last, {'name': '外公', 'role': 'admin'});
      await tester.tap(find.byKey(const ValueKey('admin-key-close')));
      await tester.pumpAndSettle();
    });
  });

  // -------------------------------------------------------------------------
  // Tab 2 & Tab 3
  // -------------------------------------------------------------------------
  group('AdminConsolePage AI 模型与配额 / 数据备份', () {
    testWidgets('Tab 2：近 7 天 Token 摘要（不含正文）+ 成员配额快捷列表 + 跳转 LlmAdminPage', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      await _pumpConsole(tester, _FakeState(), fake);

      await _switchTab(tester, 'admin-tab-ai');
      expect(find.byKey(const ValueKey('admin-open-llm-admin')), findsOneWidget);
      expect(find.text('打开 AI 模型与路由管理'), findsOneWidget);
      expect(find.text('近 7 天全员 AI Token 消耗'), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-ai-tokens-7d'))).data,
        '123,456',
      );
      expect(find.textContaining('不含对话正文'), findsOneWidget);

      // 成员配额快捷列表：点击打开同一个配额对话框。
      expect(find.byKey(const ValueKey('admin-quota-quick-m2')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-quota-quick-m3')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('admin-quota-quick-m3')));
      await tester.pumpAndSettle();
      expect(find.text('配额设置 · 爸爸'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('admin-quota-limit-field')), '2000');
      await tester.tap(find.byKey(const ValueKey('admin-quota-save')));
      await tester.pumpAndSettle();
      expect(fake.setQuotaCalls.single['id'], 'm3');
      expect(fake.setQuotaCalls.single['windowTokenLimit'], 2000);
      expect(fake.setQuotaCalls.single['allowByok'], isTrue);

      // 跳转 LlmAdminPage（完整页面，非内嵌）。
      await tester.tap(find.byKey(const ValueKey('admin-open-llm-admin')));
      await tester.pumpAndSettle();
      expect(find.byType(LlmAdminPage), findsOneWidget);
      expect(find.byType(AdminConsolePage), findsNothing);
    });

    testWidgets('Tab 3：系统健康卡片 + 一键备份更新记录列表 + 校验徽标 + 回收站入口', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      await _pumpConsole(tester, _FakeState(), fake);

      await _switchTab(tester, 'admin-tab-backup');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-stat-db-value'))).data,
        '512.0 KB',
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-stat-uploads-value'))).data,
        '3.0 MB',
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-stat-tokens-value'))).data,
        '123,456',
      );
      final lastSub =
          tester.widget<Text>(find.byKey(const ValueKey('admin-stat-backup-subtitle'))).data ?? '';
      expect(lastSub, contains('1.5 MB'));
      expect(lastSub, contains('校验通过'));

      // 最近备份记录。
      expect(find.byKey(const ValueKey('admin-backup-list')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-backup-item-lifeos-2026-12-20.db')), findsOneWidget);
      expect(
        tester.widget<Text>(
          find.byKey(const ValueKey('admin-backup-verified-lifeos-2026-12-20.db')),
        ).data,
        '已校验',
      );

      // 一键触发备份：loading 结束、列表新增记录、最近备份卡同步刷新。
      await tester.ensureVisible(find.byKey(const ValueKey('admin-backup-trigger')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-backup-trigger')));
      await tester.pumpAndSettle();
      expect(fake.triggerBackupCalls, 1);
      expect(find.textContaining('备份完成：lifeos-2026-12-21.db'), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-backup-item-lifeos-2026-12-21.db')), findsOneWidget);
      expect(
        tester.widget<Text>(
          find.byKey(const ValueKey('admin-backup-verified-lifeos-2026-12-21.db')),
        ).data,
        '已校验',
      );
      final updatedSub =
          tester.widget<Text>(find.byKey(const ValueKey('admin-stat-backup-subtitle'))).data ?? '';
      expect(updatedSub, contains('2.0 MB'));
      expect(updatedSub, contains('校验通过'));

      // 回收站入口。
      expect(find.byKey(const ValueKey('admin-open-recycle')), findsOneWidget);
    });

    testWidgets('触发备份失败：给出可读提示且不清空旧记录', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      await _pumpConsole(tester, _FakeState(), fake);
      await _switchTab(tester, 'admin-tab-backup');

      fake.failAll = true;
      await tester.ensureVisible(find.byKey(const ValueKey('admin-backup-trigger')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-backup-trigger')));
      await tester.pumpAndSettle();

      expect(find.text('服务器暂时不可用，请稍后重试'), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-backup-item-lifeos-2026-12-20.db')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-backup-trigger')), findsOneWidget);
    });
  });

  // -------------------------------------------------------------------------
  // 加载 / 错误 / 权限占位
  // -------------------------------------------------------------------------
  group('AdminConsolePage 加载与错误状态 / 权限占位', () {
    testWidgets('加载中显示进度，完成后展示成员列表', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService()..overviewGate = Completer<void>();
      await tester.pumpWidget(MaterialApp(
        home: AdminConsolePage(state: _FakeState(), service: fake),
      ));
      await tester.pump();
      expect(find.byKey(const ValueKey('admin-loading')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-member-m2')), findsNothing);

      fake.overviewGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('admin-loading')), findsNothing);
      expect(find.byKey(const ValueKey('admin-member-m2')), findsOneWidget);
    });

    testWidgets('加载失败显示错误与重试按钮，重试成功后恢复', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService()..failAll = true;
      await _pumpConsole(tester, _FakeState(), fake);

      expect(find.byKey(const ValueKey('admin-error')), findsOneWidget);
      expect(find.text('服务器暂时不可用，请稍后重试'), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-member-m2')), findsNothing);
      expect(fake.overviewCalls, 1);

      fake.failAll = false;
      await tester.tap(find.byKey(const ValueKey('admin-retry')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('admin-error')), findsNothing);
      expect(find.byKey(const ValueKey('admin-member-m2')), findsOneWidget);
      expect(fake.overviewCalls, 2);
    });

    testWidgets('非管理员：显示「仅管理员可访问」占位且不发起任何请求', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      await _pumpConsole(tester, _FakeState(admin: false), fake);

      expect(find.byKey(const ValueKey('admin_forbidden')), findsOneWidget);
      expect(find.text('仅管理员可访问'), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-loading')), findsNothing);
      expect(find.byKey(const ValueKey('admin-tab-members')), findsNothing);
      expect(fake.overviewCalls, 0);
      expect(fake.membersCalls, 0);
      expect(fake.backupListCalls, 0);
    });
  });

  // -------------------------------------------------------------------------
  // v2.0 公告管理（Tab 4）
  // -------------------------------------------------------------------------
  group('AdminConsolePage 公告管理', () {
    testWidgets('Tab 4 公告：列表显示；新建校验 / 实时预览 / 发布；编辑；删除', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService();
      fake.announcements = <Announcement>[
        const Announcement(
          id: 'ann-1',
          title: '今晚维护通知',
          body: '23:00 升级服务器',
          kind: 'maintenance',
          displayMode: 'banner',
          pinned: true,
          createdAt: '2026-12-20T10:00:00Z',
          readCount: 2,
        ),
      ];
      await _pumpConsole(tester, _FakeState(), fake);

      expect(find.byKey(const ValueKey('admin-tab-announcements')), findsOneWidget);
      await _switchTab(tester, 'admin-tab-announcements');
      expect(find.byKey(const ValueKey('admin-announcements-tab')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-announcement-ann-1')), findsOneWidget);
      expect(find.text('今晚维护通知'), findsOneWidget);
      expect(find.textContaining('已读：2'), findsOneWidget);

      // 新建：空标题校验。
      await tester.tap(find.byKey(const ValueKey('admin-announcement-new')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('announcement-editor-dialog')), findsOneWidget);
      expect(find.byKey(const ValueKey('announcement-preview')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('announcement-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('announcement-error')), findsOneWidget);
      expect(find.text('请填写公告标题'), findsOneWidget);
      expect(fake.announcementCreateCalls, isEmpty);

      // 填写字段 + 实时预览同步 + 发布。
      await tester.enterText(find.byKey(const ValueKey('announcement-title')), '升级维护公告');
      await tester.enterText(find.byKey(const ValueKey('announcement-body')), '今晚 23:30 短暂停服');
      await tester.ensureVisible(find.byKey(const ValueKey('announcement-kind-maintenance')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('announcement-kind-maintenance')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('announcement-display-banner')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('announcement-display-banner')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('announcement-pinned')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('announcement-pinned')));
      await tester.pumpAndSettle();
      // 底部保存按钮可见。
      await tester.ensureVisible(find.byKey(const ValueKey('announcement-save')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('announcement-save')));
      await tester.pumpAndSettle();

      expect(fake.announcementCreateCalls, hasLength(1));
      final createBody = fake.announcementCreateCalls.first;
      expect(createBody['title'], '升级维护公告');
      expect(createBody['kind'], 'maintenance');
      expect(createBody['display_mode'], 'banner');
      expect(createBody['pinned'], isTrue);
      expect(createBody['target_scope'], 'all');
      expect(find.byKey(const ValueKey('announcement-editor-dialog')), findsNothing);
      expect(find.byKey(const ValueKey('admin-announcement-ann-2')), findsOneWidget);
      expect(find.text('升级维护公告'), findsOneWidget);
      expect(find.textContaining('已发布公告'), findsOneWidget);

      // 编辑新公告：修改标题并保存。
      await tester.ensureVisible(find.byKey(const ValueKey('admin-announcement-edit-ann-2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-announcement-edit-ann-2')));
      await tester.pumpAndSettle();
      expect(find.text('编辑公告'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('announcement-title')), '升级维护公告（修订）');
      await tester.tap(find.byKey(const ValueKey('announcement-save')));
      await tester.pumpAndSettle();
      expect(fake.announcementUpdateCalls, hasLength(1));
      expect(fake.announcementUpdateCalls.first['id'], 'ann-2');
      expect(fake.announcementUpdateCalls.first['title'], '升级维护公告（修订）');
      expect(find.text('升级维护公告（修订）'), findsOneWidget);

      // 删除公告（确认对话框）。
      await tester.ensureVisible(find.byKey(const ValueKey('admin-announcement-delete-ann-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-announcement-delete-ann-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('announcement-delete-confirm')));
      await tester.pumpAndSettle();
      expect(fake.announcementDeleteCalls, <String>['ann-1']);
      expect(find.byKey(const ValueKey('admin-announcement-ann-1')), findsNothing);
      expect(find.byKey(const ValueKey('admin-announcement-ann-2')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('公告列表加载失败显示可读错误且不影响其它 Tab', (tester) async {
      _useSurface(tester);
      final fake = _FakeAdminService()..failAnnouncements = true;
      await _pumpConsole(tester, _FakeState(), fake);
      expect(find.byKey(const ValueKey('admin-members-tab')), findsOneWidget);
      await _switchTab(tester, 'admin-tab-announcements');
      expect(find.byKey(const ValueKey('admin-announcements-error')), findsOneWidget);
      expect(find.textContaining('公告加载失败'), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-announcement-new')), findsOneWidget);
    });
  });

  // -------------------------------------------------------------------------
  // AppDrawer 角色门禁
  // -------------------------------------------------------------------------
  group('AppDrawer 管理员控制台入口', () {
    testWidgets('管理员：侧栏显示管理员控制台快捷入口并进入 AdminConsolePage', (tester) async {
      _useSurface(tester);
      await _pumpDrawer(tester, _FakeState());

      final shortcut = find.byKey(const ValueKey('drawer_admin_console'));
      expect(shortcut, findsOneWidget);
      expect(find.text('管理员控制台'), findsOneWidget);
      // 既有管理员专属开关仍保留。
      expect(find.byKey(const ValueKey('drawer_v18_switch_admin_ledger')), findsOneWidget);

      await tester.ensureVisible(shortcut);
      await tester.pumpAndSettle();
      await tester.tap(shortcut);
      await tester.pumpAndSettle();
      expect(find.byType(AdminConsolePage), findsOneWidget);
      expect(find.byType(AppDrawer), findsNothing);
    });

    testWidgets('普通成员：侧栏不暴露管理员控制台或任何管理员 / 运维入口', (tester) async {
      _useSurface(tester);
      await _pumpDrawer(tester, _FakeState(admin: false));

      expect(find.byKey(const ValueKey('drawer_admin_console')), findsNothing);
      expect(find.text('管理员控制台'), findsNothing);
      expect(find.byKey(const ValueKey('drawer_v18_switch_admin_ledger')), findsNothing);
      expect(find.text('整合家庭账单（仅管理员）'), findsNothing);
      expect(find.textContaining('仅管理员'), findsNothing);
      expect(find.textContaining('LLM 路由'), findsNothing);
      expect(find.textContaining('服务器备份'), findsNothing);
    });
  });
}
