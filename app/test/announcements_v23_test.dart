// v2.3 §10.1 公告验收：
//  - 公告模板补停机 / 上线 / 迁移（维护为既有）；
//  - 定时生效 / 到期收起 / 已读统计 / 消息中心未读再提醒与已结束分组；
//  - 管理端展示状态与已读统计，客户端横幅防御未来/过期公告。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/admin_console_page.dart';
import 'package:lifeos_app/pages/message_center_page.dart';
import 'package:lifeos_app/services/admin_service.dart';
import 'package:lifeos_app/services/announcement_service.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/announcement_utils.dart';
import 'package:lifeos_app/widgets/announcement_banner.dart';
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
  String? startsAt,
  String? endsAt,
  String createdAt = '2026-01-01T00:00:00Z',
  bool pinned = false,
  int readCount = 0,
  String? readAt,
}) {
  return <String, dynamic>{
    'id': id,
    'title': title,
    'body': body,
    'kind': kind,
    'starts_at': startsAt,
    'ends_at': endsAt,
    'target_scope': 'all',
    'target_roles_json': '[]',
    'target_member_ids_json': '[]',
    'display_mode': displayMode,
    'dismissible': 1,
    'pinned': pinned ? 1 : 0,
    'created_by': 'm-admin',
    'created_at': createdAt,
    'updated_at': createdAt,
    'read_at': readAt,
    'dismissed_at': null,
    'is_read': readAt != null,
    'is_dismissed': false,
    'read_count': readCount,
  };
}

String _iso(DateTime dt) => dt.toUtc().toIso8601String();

void _useSurface(WidgetTester tester, [Size size = const Size(420, 1200)]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

class _AdminFakeState extends AppState {
  _AdminFakeState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'admin-key';
    currentMember = <String, dynamic>{'id': 'm-admin', 'name': '管理员', 'role': 'admin'};
  }
}

class _AdminFakeService extends AdminService {
  _AdminFakeService(this.announcements) : super(baseUrl: 'http://fake.local', apiKey: 'k');

  final List<Announcement> announcements;

  @override
  Future<AdminOverview> getOverview() async => const AdminOverview(
        membersTotal: 2,
        membersActive: 2,
        membersOnline: 1,
        version: '1.9.0',
      );

  @override
  Future<List<AdminMember>> listMembers() async => const <AdminMember>[];

  @override
  Future<List<AdminBackup>> listBackups() async => const <AdminBackup>[];

  @override
  Future<List<Announcement>> listAnnouncements({bool includeDeleted = false}) async =>
      announcements;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('公告模板（维护 / 停机 / 上线 / 迁移）', () {
    test('模板目录含维护、停机、上线、迁移，字段与默认时间窗齐全且可编辑', () {
      final ids = kAnnouncementTemplates.map((t) => t.id).toList();
      for (final id in const ['maintenance', 'downtime', 'release', 'migration']) {
        expect(ids, contains(id), reason: id);
      }
      final labels = kAnnouncementTemplates.map((t) => t.label).toList();
      expect(labels.any((l) => l.contains('维护')), isTrue);
      expect(labels.any((l) => l.contains('停机')), isTrue);
      expect(labels.any((l) => l.contains('上线')), isTrue);
      expect(labels.any((l) => l.contains('迁移')), isTrue);
      for (final id in const ['downtime', 'release', 'migration']) {
        final tpl = announcementTemplateById(id)!;
        expect(tpl.title, isNotEmpty);
        expect(tpl.body, isNotEmpty);
        expect(const ['info', 'maintenance', 'important'], contains(tpl.kind));
        expect(const ['banner', 'popup', 'message'], contains(tpl.displayMode));
        expect(tpl.window, isNotNull);
        expect(tpl.window!, greaterThan(Duration.zero));
      }
    });
  });

  group('时间窗 / 已读统计 / 未读再提醒纯函数', () {
    final now = DateTime.utc(2026, 12, 21, 12);

    test('定时生效与到期收起：未来不展示、过期归入已结束', () {
      final active = Announcement(
        id: 'a',
        title: '生效中',
        startsAt: '2026-12-21T00:00:00Z',
        endsAt: '2026-12-22T00:00:00Z',
      );
      final future = Announcement(id: 'f', title: '未来', startsAt: '2026-12-22T00:00:00Z');
      final expired = Announcement(id: 'e', title: '过期', endsAt: '2026-12-20T00:00:00Z');
      expect(announcementWindowStatus(active, now), AnnouncementWindowStatus.active);
      expect(announcementWindowStatusLabel(future, now), '待生效');
      expect(announcementWindowStatusLabel(expired, now), '已结束');
      expect(
        activeAnnouncementsAt(<Announcement>[active, future, expired], now).map((a) => a.id),
        <String>['a'],
      );
      expect(
        expiredAnnouncementsAt(<Announcement>[active, future, expired], now).map((a) => a.id),
        <String>['e'],
      );
    });

    test('未读统计与未读再提醒：仅未读重要/维护且超阈值触发', () {
      final unreadImportant = Announcement(
        id: 'i',
        title: '重要',
        kind: 'important',
        createdAt: '2026-12-20T00:00:00Z',
      );
      final young = Announcement(
        id: 'y',
        title: '刚发布',
        kind: 'maintenance',
        createdAt: '2026-12-21T08:00:00Z',
      );
      final read = Announcement(
        id: 'r',
        title: '已读',
        kind: 'important',
        createdAt: '2026-12-19T00:00:00Z',
        isRead: true,
      );
      final dismissed = Announcement(
        id: 'd',
        title: '已关闭',
        kind: 'important',
        createdAt: '2026-12-19T00:00:00Z',
        isDismissed: true,
      );
      final info = Announcement(
        id: 'n',
        title: '信息',
        kind: 'info',
        createdAt: '2026-12-19T00:00:00Z',
      );
      final expired = Announcement(
        id: 'x',
        title: '过期',
        kind: 'important',
        createdAt: '2026-12-19T00:00:00Z',
        endsAt: '2026-12-20T00:00:00Z',
      );
      expect(announcementUnreadCounts(<Announcement>[unreadImportant, young, read, info]),
          (unread: 3, importantUnread: 2));
      expect(announcementNeedsReminder(unreadImportant, now), isTrue);
      expect(announcementNeedsReminder(young, now), isFalse);
      expect(announcementNeedsReminder(read, now), isFalse);
      expect(announcementNeedsReminder(dismissed, now), isFalse);
      expect(announcementNeedsReminder(info, now), isFalse);
      expect(announcementNeedsReminder(expired, now), isFalse);
    });
  });

  group('客户端展示：横幅 / 消息中心 / 管理端', () {
    testWidgets('客户端横幅：未来与过期公告不提前/不残留展示', (tester) async {
      _useSurface(tester, const Size(400, 500));
      final now = DateTime.now().toUtc();
      final active = _ann(
        id: 'act',
        title: '正在生效的维护',
        kind: 'maintenance',
        startsAt: _iso(now.subtract(const Duration(hours: 1))),
        endsAt: _iso(now.add(const Duration(hours: 3))),
      );
      final future = _ann(
        id: 'fut',
        title: '定时生效公告',
        startsAt: _iso(now.add(const Duration(days: 1))),
      );
      final expired = _ann(
        id: 'exp',
        title: '已到期公告',
        endsAt: _iso(now.subtract(const Duration(hours: 1))),
      );
      final client = MockClient((req) async {
        if (req.url.path == '/api/announcements') {
          return _jsonResp(<String, dynamic>{
            'announcements': <Map<String, dynamic>>[future, expired, active],
          });
        }
        return _jsonResp(<String, dynamic>{'ok': true});
      });
      final svc = AnnouncementService(baseUrl: 'http://fake.local', apiKey: 'k', client: client);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: AnnouncementBannerHost(service: svc, enablePopup: false)),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('announcement_banner_act')), findsOneWidget);
      expect(find.byKey(const ValueKey('announcement_banner_fut')), findsNothing);
      expect(find.byKey(const ValueKey('announcement_banner_exp')), findsNothing);

      // 仅未来公告 → 零高度宿主。
      final futureOnly = AnnouncementService(
        baseUrl: 'http://fake.local',
        apiKey: 'k',
        client: MockClient((req) async => _jsonResp(<String, dynamic>{
              'announcements': <Map<String, dynamic>>[future],
            })),
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: AnnouncementBannerHost(
            key: const ValueKey('host_future_only'),
            service: futureOnly,
            enablePopup: false,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('announcement_banner_host_empty')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('消息中心：未读汇总 / 未读再提醒 / 未来不提前 / 已结束折叠', (tester) async {
      _useSurface(tester, const Size(400, 1000));
      final now = DateTime.now().toUtc();
      final activeImportant = _ann(
        id: 'imp',
        title: '重要未读公告',
        kind: 'important',
        createdAt: _iso(now.subtract(const Duration(days: 2))),
        startsAt: _iso(now.subtract(const Duration(days: 2))),
        endsAt: _iso(now.add(const Duration(days: 2))),
      );
      final activeRead = _ann(
        id: 'read',
        title: '已读信息',
        kind: 'info',
        readAt: _iso(now.subtract(const Duration(hours: 1))),
      );
      final expired = _ann(
        id: 'old',
        title: '已结束公告',
        endsAt: _iso(now.subtract(const Duration(days: 1))),
      );
      final future = _ann(
        id: 'fut',
        title: '未到时间公告',
        startsAt: _iso(now.add(const Duration(days: 1))),
      );
      final client = MockClient((req) async {
        if (req.url.path == '/api/announcements') {
          return _jsonResp(<String, dynamic>{
            'announcements': <Map<String, dynamic>>[activeImportant, activeRead, expired, future],
          });
        }
        return _jsonResp(<String, dynamic>{'ok': true});
      });
      final svc = AnnouncementService(baseUrl: 'http://fake.local', apiKey: 'k', client: client);
      await tester.pumpWidget(MaterialApp(
        home: MessageCenterPage(state: AppState(), service: svc),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('message_center_item_imp')), findsOneWidget);
      expect(find.byKey(const ValueKey('message_center_item_read')), findsOneWidget);
      expect(find.byKey(const ValueKey('message_center_item_fut')), findsNothing,
          reason: '未到开始时间不提前展示');
      expect(find.byKey(const ValueKey('message_center_item_old')), findsNothing,
          reason: '到期公告默认折叠在已结束');

      final summary = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('message_center_unread_summary')),
          matching: find.byType(Text),
        ),
      );
      expect(summary.data, contains('未读 1 条'));
      expect(summary.data, contains('重要/维护未读 1 条'));
      expect(find.byKey(const ValueKey('message_center_remind_imp')), findsOneWidget);
      expect(find.byKey(const ValueKey('message_center_remind_read')), findsNothing);

      // 展开「已结束」可看到到期公告。
      expect(find.text('已结束（1）'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('message_center_expired_toggle')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('message_center_item_old')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('管理端公告：模板可填新字段，列表展示状态与已读统计', (tester) async {
      _useSurface(tester, const Size(440, 1600));
      final now = DateTime.now().toUtc();
      final active = Announcement(
        id: 'ann-act',
        title: '正在生效',
        kind: 'important',
        startsAt: _iso(now.subtract(const Duration(hours: 1))),
        endsAt: _iso(now.add(const Duration(days: 1))),
        pinned: true,
        readCount: 3,
      );
      final expired = Announcement(
        id: 'ann-old',
        title: '已到期',
        endsAt: _iso(now.subtract(const Duration(days: 1))),
        readCount: 1,
      );
      final future = Announcement(
        id: 'ann-fut',
        title: '定时上线',
        startsAt: _iso(now.add(const Duration(days: 1))),
        readCount: 0,
      );
      final fake = _AdminFakeService(<Announcement>[active, expired, future]);
      await tester.pumpWidget(MaterialApp(
        home: AdminConsolePage(state: _AdminFakeState(), service: fake),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-tab-announcements')));
      await tester.pumpAndSettle();

      final statusActive = tester.widget<Text>(
        find.byKey(const ValueKey('admin-announcement-status-ann-act')),
      );
      expect(statusActive.data, contains('状态：生效中'));
      expect(statusActive.data, contains('已读：3'));
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-announcement-status-ann-old'))).data,
        contains('状态：已结束'),
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-announcement-status-ann-fut'))).data,
        contains('状态：待生效'),
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('admin-announcement-reads-ann-act'))).data,
        contains('已读统计：3 人已读'),
      );

      // 新建公告 → 使用「停机通知」模板填充可编辑字段。
      await tester.ensureVisible(find.byKey(const ValueKey('admin-announcement-new')));
      await tester.tap(find.byKey(const ValueKey('admin-announcement-new')));
      await tester.pumpAndSettle();
      final downtime = find.byKey(const ValueKey('announcement-template-downtime'));
      await tester.ensureVisible(downtime);
      await tester.tap(downtime);
      await tester.pumpAndSettle();
      String fieldText(String key) =>
          tester.widget<TextField>(find.byKey(ValueKey(key))).controller?.text ?? '';
      expect(fieldText('announcement-title'), '服务停机通知');
      expect(fieldText('announcement-body'), contains('停机'));
      expect(fieldText('announcement-starts-at'), isNotEmpty);
      expect(fieldText('announcement-ends-at'), isNotEmpty);
      final starts = DateTime.parse(fieldText('announcement-starts-at'));
      final ends = DateTime.parse(fieldText('announcement-ends-at'));
      expect(ends.difference(starts), const Duration(hours: 6));
      expect(
        tester.widget<ChoiceChip>(find.byKey(const ValueKey('announcement-kind-maintenance'))).selected,
        isTrue,
      );
      expect(
        tester.widget<ChoiceChip>(find.byKey(const ValueKey('announcement-display-popup'))).selected,
        isTrue,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
