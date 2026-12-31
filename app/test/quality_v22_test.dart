// v2.2 P1 交互收尾 + 数据质量回归测试：
//  - ActionPage 各页加号绑定本页主操作 + 长按其他新增方式；记账常驻记一笔/待核对/搜索/工具面板；
//  - 待核对单笔/批量确认后可撤销（saveTransaction 恢复 confirm_status=pending）；
//  - FamilyHubPage 入口排序（family_hub_order_v1）与 FamilyPage 加号按分区绑定；
//  - BillImportPage 重复/冲突/错误解释与结果视图解析；
//  - AdminConsolePage 公告模板填充字段 + 实时预览（含覆盖确认）；
//  - AutoRecordGuidePage 最近自动记账核验列表与「这不是账单」误判标记。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/pages/admin_console_page.dart';
import 'package:lifeos_app/pages/auto_record_guide_page.dart';
import 'package:lifeos_app/pages/family_hub_page.dart';
import 'package:lifeos_app/pages/family_page.dart';
import 'package:lifeos_app/pages/life_planner/bill_import_page.dart';
import 'package:lifeos_app/services/admin_service.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/announcement_service.dart';
import 'package:lifeos_app/services/capture_health.dart';
import 'package:lifeos_app/services/payment_inbox_service.dart' show paymentReviewIdOf;
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------------------
// Fakes
// ---------------------------------------------------------------------------

class _ActionFakeState extends AppState {
  _ActionFakeState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = {'id': 'm1', 'name': '甲', 'role': 'member'};
  }

  final List<String> confirmCalls = <String>[];
  final List<Map<String, dynamic>> saveCalls = <Map<String, dynamic>>[];
  final List<String> rejectCalls = <String>[];

  @override
  Future<void> syncAll() async {}

  @override
  Future<void> confirmTransaction(Map<String, dynamic> tx) async {
    confirmCalls.add(tx['id'].toString());
    final idx = transactions.indexWhere((e) => e['id']?.toString() == tx['id']?.toString());
    if (idx >= 0) {
      transactions[idx] = {...transactions[idx], 'confirm_status': 'confirmed'};
    }
    notifyListeners();
  }

  @override
  Future<void> saveTransaction(Map<String, dynamic> tx) async {
    saveCalls.add(Map<String, dynamic>.from(tx));
    final idx = transactions.indexWhere((e) => e['id']?.toString() == tx['id']?.toString());
    if (idx >= 0) {
      transactions[idx] = {...transactions[idx], ...tx};
    }
    notifyListeners();
  }

  @override
  Future<void> rejectTransactionAsBill(Map<String, dynamic> tx) async {
    rejectCalls.add(tx['id'].toString());
    transactions.removeWhere((e) => e['id']?.toString() == tx['id']?.toString());
    notifyListeners();
  }
}

class _FamilyFakeState extends AppState {
  _FamilyFakeState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = {'id': 'me', 'name': '我', 'role': 'member'};
  }

  @override
  Future<void> syncAll() async {}

  @override
  Future<String> loadChatDraft() async => '';
}

class _ImportFakeState extends AppState {
  _ImportFakeState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = {'id': 'me', 'name': '我', 'role': 'member'};
  }

  Map<String, dynamic> importResult = <String, dynamic>{
    'imported': 0,
    'skipped': 0,
    'errors': <dynamic>[],
  };
  String? lastCsv;
  int syncAllCalls = 0;

  @override
  Future<Map<String, dynamic>> importTransactionsCsv(
    String csv, {
    List<Map<String, dynamic>> associations = const <Map<String, dynamic>>[],
  }) async {
    lastCsv = csv;
    return <String, dynamic>{
      ...importResult,
      'errors': importResult['errors'] ?? <dynamic>[],
    };
  }

  @override
  Future<void> syncAll() async {
    syncAllCalls += 1;
  }
}

class _AdminFakeState extends AppState {
  _AdminFakeState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'admin-key';
    currentMember = {'id': 'm-admin', 'name': '管理员', 'role': 'admin'};
  }
}

class _AdminFakeService extends AdminService {
  _AdminFakeService() : super(baseUrl: 'http://fake.local', apiKey: 'k');

  final List<AnnouncementDraft> createdDrafts = <AnnouncementDraft>[];

  @override
  Future<AdminOverview> getOverview() async => const AdminOverview(
        membersTotal: 1,
        membersActive: 1,
        membersOnline: 1,
        version: '1.9.0',
      );

  @override
  Future<List<AdminMember>> listMembers() async => const <AdminMember>[];

  @override
  Future<List<AdminBackup>> listBackups() async => const <AdminBackup>[];

  @override
  Future<List<Announcement>> listAnnouncements({bool includeDeleted = false}) async =>
      const <Announcement>[];

  @override
  Future<Announcement> createAnnouncement(AnnouncementDraft draft) async {
    createdDrafts.add(draft);
    return Announcement(
      id: 'ann-${createdDrafts.length}',
      title: draft.title,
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
    );
  }
}

class _GuideHealthService extends CaptureHealthService {
  @override
  Future<CaptureHealth> fetch() async => CaptureHealth(
        available: true,
        notificationAccess: true,
        batteryOptimizationIgnored: true,
        batteryOptimizationSupported: true,
        autostartSettingsAvailable: 'unknown',
        manufacturer: 'HONOR',
        lastEventAt: DateTime(2026, 12, 20, 17, 30),
        pendingPaymentCount: 1,
        pendingReviewCount: 1,
      );
}

class _GuideFakeState extends AppState {
  _GuideFakeState() {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    currentMember = {'id': 'm1', 'name': '甲', 'role': 'member'};
  }

  final List<String> rejectedTx = <String>[];
  final List<String> rejectedReviews = <String>[];

  @override
  Future<void> syncAll() async {}

  @override
  Future<void> rejectTransactionAsBill(Map<String, dynamic> tx) async {
    rejectedTx.add(tx['id'].toString());
    transactions.removeWhere((e) => e['id']?.toString() == tx['id']?.toString());
    notifyListeners();
  }

  @override
  Future<void> rejectPaymentReviewAsBill(String reviewId, {Map<String, dynamic>? review}) async {
    rejectedReviews.add(reviewId);
    paymentReviews = paymentReviews
        .where((r) => paymentReviewIdOf(r) != reviewId)
        .toList();
    notifyListeners();
  }
}

void _useSurface(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
}

Map<String, dynamic> _tx({
  required String id,
  required double amount,
  String type = 'expense',
  String category = '餐饮',
  String note = '',
  String confirmStatus = 'confirmed',
}) {
  // 默认落在「今天」：记账页按天分组，非今天的日期分组默认折叠，
  // 固定写死历史日期会让列表进入页面时看不到这些账目。
  final now = DateTime.now().toUtc().toIso8601String();
  return <String, dynamic>{
      'id': id,
      'amount': amount,
      'type': type,
      'category': category,
      'note': note,
      'confirm_status': confirmStatus,
      'owner_id': 'm1',
      'source': 'manual',
      'occurred_at': now,
      'created_at': now,
    };
}


/// 已通过服务端重复/冲突核查的假客户端（空核对列表 + 合法账本统计）。
class _VerifiedQualityClient extends LifeOsApiClient {
  _VerifiedQualityClient()
    : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-key');
  @override
  Future<Map<String, dynamic>> getReconcileToday() async =>
      <String, dynamic>{
        'date': '2026-12-21',
        'items': <dynamic>[],
        'needs_me_count': 0,
        'retrying_count': 0,
      };
  @override
  Future<Map<String, dynamic>> getLedgerTransactions({
    bool confirmed = false,
    String? from,
    String? to,
    String scope = 'all',
    String type = 'all',
    String? q,
    double? amount,
    double? minAmount,
    double? maxAmount,
    int limit = 30,
    String? cursor,
  }) async => <String, dynamic>{
    'items': <dynamic>[],
    'next_cursor': null,
    'has_more': false,
    'total_count': 0,
    'net_cents': 0,
    'refund_cents': 0,
    'income_cents': 0,
    'family_net_cents': 0,
    'personal_net_cents': 0,
    'days': <String, dynamic>{},
  };
}

/// 批量确认要求服务端已完成重复核查；该用例保留原批量确认/撤销断言，同时满足核查前置。
class _VerifiedActionFakeState extends _ActionFakeState {
  @override
  LifeOsApiClient get client => _VerifiedQualityClient();
}

Map<String, dynamic> _pendingTx({String id = 'p1', double amount = 25.5}) => <String, dynamic>{
      'id': id,
      'owner_id': 'm1',
      'amount': amount,
      'type': 'expense',
      'category': '餐饮',
      'category_source': 'parser',
      'category_confidence': 0.9,
      'counterparty': '瑞幸咖啡',
      'source': 'auto_notification',
      'confirm_status': 'pending',
      'note': '微信支付 自动识别',
      'occurred_at': '2026-12-21T02:00:00.000Z',
      'created_at': '2026-12-21T02:00:00.000Z',
    };

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  // -------------------------------------------------------------------------
  // 纯函数 helpers
  // -------------------------------------------------------------------------
  group('纯函数 helpers', () {
    test('ledgerTransactionMatchesQuery：备注/分类/对方/金额/空查询', () {
      final tx = _tx(id: 't1', amount: 1234.5, note: '年终聚餐', category: '餐饮')
        ..['counterparty'] = '海底捞';
      expect(ledgerTransactionMatchesQuery(tx, ''), isTrue);
      expect(ledgerTransactionMatchesQuery(tx, '   '), isTrue);
      expect(ledgerTransactionMatchesQuery(tx, '聚餐'), isTrue);
      expect(ledgerTransactionMatchesQuery(tx, '餐饮'), isTrue);
      expect(ledgerTransactionMatchesQuery(tx, '海底'), isTrue);
      expect(ledgerTransactionMatchesQuery(tx, '1234.50'), isTrue);
      expect(ledgerTransactionMatchesQuery(tx, '¥1234.5'), isTrue);
      expect(ledgerTransactionMatchesQuery(tx, '1234'), isTrue);
      expect(ledgerTransactionMatchesQuery(tx, '不存在'), isFalse);
      expect(ledgerTransactionMatchesQuery(_tx(id: 't2', amount: 8, note: '地铁'), '8.00'), isTrue);
    });

    test('normalizeFamilyHubOrder：丢弃未知/重复，补齐缺失，默认顺序稳定', () {
      expect(normalizeFamilyHubOrder(null), <String>['album', 'chat', 'memories', 'weekly']);
      expect(normalizeFamilyHubOrder(<String>[]), <String>['album', 'chat', 'memories', 'weekly']);
      expect(
        normalizeFamilyHubOrder(<String>['weekly', 'unknown', 'weekly', 'album']),
        <String>['weekly', 'album', 'chat', 'memories'],
      );
    });

    test('parseBillImportResultView：容错解析 imported/skipped/errors/payment_events', () {
      final v = parseBillImportResultView(<String, dynamic>{
        'imported': 2,
        'skipped': 3,
        'errors': <dynamic>[
          <String, dynamic>{'row': 5, 'message': '金额格式不正确'},
          <String, dynamic>{'row': 6, 'message': '日期格式不正确'},
        ],
        'payment_events': <String, dynamic>{'created': 1, 'skipped': 2},
      });
      expect(v.imported, 2);
      expect(v.skipped, 3);
      expect(v.errorCount, 2);
      expect(v.eventCreated, 1);
      expect(v.eventSkipped, 2);
      expect(v.hasPaymentEvents, isTrue);
      expect(v.hasSkipped, isTrue);
      expect(v.hasErrors, isTrue);
      expect(v.hasEventSkipped, isTrue);
      expect(v.skippedHint, contains('跳过 3 条'));
      expect(v.skippedHint, contains('重复项不会再次入账，可在账单列表核对'));
      expect(v.errorHint, contains('服务端未导入 2 行'));
      expect(v.eventSkippedHint, contains('跳过 2 条'));

      final empty = parseBillImportResultView(null);
      expect(empty.imported, 0);
      expect(empty.hasPaymentEvents, isFalse);
      expect(empty.hasSkipped, isFalse);
      final stringy = parseBillImportResultView(<String, dynamic>{
        'imported': '4',
        'skipped': '1',
        'errors': 'bad',
      });
      expect(stringy.imported, 4);
      expect(stringy.skipped, 1);
      expect(stringy.errorCount, 0);
    });

    test('公告模板预设：ID 可查、字段与默认时间窗齐全', () {
      final maintenance = announcementTemplateById('maintenance')!;
      expect(maintenance.title, contains('维护'));
      expect(maintenance.kind, 'maintenance');
      expect(maintenance.displayMode, 'banner');
      expect(maintenance.targetScope, 'all');
      expect(maintenance.pinned, isTrue);
      expect(maintenance.window, const Duration(hours: 4));

      final important = announcementTemplateById('important')!;
      expect(important.kind, 'important');
      expect(important.displayMode, 'popup');

      final event = announcementTemplateById('event')!;
      expect(event.kind, 'info');

      final blank = announcementTemplateById('blank')!;
      expect(blank.title, isEmpty);
      expect(blank.body, isEmpty);
      expect(blank.window, isNull);
      expect(announcementTemplateById('nope'), isNull);
      // v2.3 §10.1：补停机 / 上线 / 迁移模板（维护为既有 maintenance）。
      final downtime = announcementTemplateById('downtime')!;
      expect(downtime.kind, 'maintenance');
      expect(downtime.displayMode, 'popup');
      expect(downtime.window, isNotNull);
      final release = announcementTemplateById('release')!;
      expect(release.kind, 'info');
      expect(release.displayMode, 'banner');
      final migration = announcementTemplateById('migration')!;
      expect(migration.kind, 'maintenance');
      expect(migration.window, isNotNull);
      expect(kAnnouncementTemplates.length, 7);
    });
  });

  // -------------------------------------------------------------------------
  // ActionPage：FAB 绑定 / 长按 / 搜索 / 工具 / 确认撤销
  // -------------------------------------------------------------------------
  group('ActionPage 加号绑定与记账常驻操作', () {
    testWidgets('各 Tab 加号直绑本页主操作；长按弹出其他快捷新增方式', (tester) async {
      _useSurface(tester, const Size(400, 1400));
      final state = _ActionFakeState();
      state.todos = [
        {'id': 't1', 'title': '已有待办', 'is_completed': 0, 'is_top_focus': 0},
      ];

      // 待办 Tab：点击 FAB → 新增待办对话框；长按 → 快捷新增面板。
      await tester.pumpWidget(MaterialApp(home: ActionPage(state: state)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('action-fab')), findsOneWidget);
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.text('新增私有待办'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      await tester.longPress(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.text('快捷新增'), findsOneWidget);
      expect(find.byKey(const ValueKey('quick-add-todo')), findsOneWidget);
      expect(find.byKey(const ValueKey('quick-add-transaction')), findsOneWidget);
      expect(find.byKey(const ValueKey('quick-add-goal')), findsOneWidget);
      expect(find.byKey(const ValueKey('quick-add-inbox')), findsOneWidget);
      // 关闭面板（点遮罩）。
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(find.text('快捷新增'), findsNothing);

      // 记账 Tab：R4 修复后只保留常驻区「记一笔」一处主操作，不渲染重复 FAB。
      await tester.tap(find.text('记账'));
      await tester.pumpAndSettle();
      expect(find.byType(FloatingActionButton), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ledger-quick-add')));
      await tester.pumpAndSettle();
      expect(find.text('记一笔（个人私密账本）'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 目标 Tab：点击 FAB → 新增个人目标。
      await tester.tap(find.text('目标'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.text('新增个人目标'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 收集箱 Tab：点击 FAB → 记入收集箱。
      await tester.tap(find.text('收集箱'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.text('记入收集箱（支持文字 / 链接 / 图片）'), findsOneWidget);
      // 收集箱对话框无「取消」按钮：点遮罩关闭。
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('记账页：常驻记一笔/待核对/工具；低频操作收进工具面板且入口不丢', (tester) async {
      _useSurface(tester, const Size(400, 1800));
      final state = _ActionFakeState();
      await tester.pumpWidget(MaterialApp(home: ActionPage(state: state, initialTab: 1)));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('ledger-quick-add')), findsOneWidget);
      expect(find.byKey(const ValueKey('ledger-reconcile-entry')), findsOneWidget);
      expect(find.byKey(const ValueKey('ledger-tools-button')), findsOneWidget);
      // 低频入口默认收起（不在首屏铺开），但工具面板里全部可点。
      expect(find.byKey(const ValueKey('ledger-import')), findsNothing);

      await tester.ensureVisible(find.byKey(const ValueKey('ledger-quick-add')));
      await tester.tap(find.byKey(const ValueKey('ledger-quick-add')));
      await tester.pumpAndSettle();
      expect(find.text('记一笔（个人私密账本）'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const ValueKey('ledger-tools-button')));
      await tester.tap(find.byKey(const ValueKey('ledger-tools-button')));
      await tester.pumpAndSettle();
      expect(find.text('记账工具'), findsOneWidget);
      for (final key in <String>[
        'ledger-import',
        'ledger-recurring',
        'ledger-aa',
        'ledger-payment-inbox-entry',
        'ledger-budget-period',
        'ledger-life-planner',
        'reimburse_entry',
      ]) {
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: '工具面板不丢入口：$key');
        expect(
          tester.widget<InkWell>(find.byKey(ValueKey(key))).onTap,
          isNotNull,
          reason: '工具面板入口应可点击：$key',
        );
      }
      // 「导入账单」与「账单导入向导」已合并为同一个入口：面板中保留可点击的
      // 「导入账单」，点开进入账单导入向导页（不再单独保留 wizard 快捷项）。
      expect(find.text('导入账单'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ledger-import')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('bill-import-page')), findsOneWidget);
      expect(find.text('账单导入向导'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ledger-tools-button')), findsOneWidget);
    });

    testWidgets('记账搜索：与筛选同源，列表与汇总同步收敛；无匹配给出明确空态；可清空恢复', (tester) async {
      _useSurface(tester, const Size(400, 2000));
      final state = _ActionFakeState();
      state.transactions = [
        _tx(id: 'tx1', amount: 100, type: 'expense', category: '餐饮', note: '年终聚餐'),
        _tx(id: 'tx2', amount: 20000, type: 'income', category: '工资', note: '本月工资'),
        _tx(id: 'tx3', amount: 500, type: 'expense', category: '交通', note: '高铁票'),
      ];
      await tester.pumpWidget(MaterialApp(home: ActionPage(state: state, initialTab: 1)));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('ledger-tx-tx1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ledger-tx-tx2')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('ledger-header-search')));
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('ledger_search_input'));
      await tester.enterText(field,'工资');
      await tester.pump(const Duration(milliseconds:350));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ledger_search_item_tx2')),findsOneWidget);
      expect(find.byKey(const ValueKey('ledger_search_item_tx1')),findsNothing);
      expect(find.byKey(const ValueKey('ledger_search_item_tx3')),findsNothing);
      expect(find.textContaining('命中 1 笔 · 净支出 ¥0.00'),findsOneWidget);
      expect(find.textContaining('20000.00'),findsWidgets);
      await tester.tap(find.text('全部收支'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('支出').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('没有匹配的账单'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ledger_search_clear_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ledger_search_item_tx1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ledger_search_item_tx3')), findsOneWidget);
      expect(find.byKey(const ValueKey('ledger_search_item_tx2')), findsNothing);
      expect(find.byKey(const ValueKey('ledger-tx-tx2')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('待核对单笔确认后可撤销：saveTransaction 恢复 confirm_status=pending', (tester) async {
      _useSurface(tester, const Size(400, 2000));
      final state = _ActionFakeState();
      state.transactions = [_pendingTx(id: 'p1')];
      await tester.pumpWidget(MaterialApp(home: ActionPage(state: state, initialTab: 1)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ledger-reconcile-entry')));
      await tester.pumpAndSettle();
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const ValueKey('ledger-confirm-pending-p1')));
      await tester.tap(find.byKey(const ValueKey('ledger-confirm-pending-p1')));
      await tester.pumpAndSettle();
      expect(state.confirmCalls, <String>['p1']);
      expect(find.byKey(const ValueKey('ledger-pending-p1')), findsNothing);
      expect(find.text('已确认入账'), findsOneWidget);

      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      expect(state.saveCalls, hasLength(1));
      expect(state.saveCalls.single, <String, dynamic>{'id': 'p1', 'confirm_status': 'pending'});
      expect(find.byKey(const ValueKey('ledger-pending-p1')), findsOneWidget);
      expect(find.text('已撤销确认，恢复为待核对'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('待核对批量确认后可整体撤销', (tester) async {
      _useSurface(tester, const Size(400, 2000));
      final state = _VerifiedActionFakeState();
      state.transactions = [_pendingTx(id: 'p1'), _pendingTx(id: 'p2')];
      await tester.pumpWidget(MaterialApp(home: ActionPage(state: state, initialTab: 1)));
      await tester.pumpAndSettle();

      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ledger-reconcile-entry')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('ledger-confirm-all-pending')));
      await tester.tap(find.byKey(const ValueKey('ledger-confirm-all-pending')));
      await tester.pumpAndSettle();
      expect(state.confirmCalls, unorderedEquals(<String>['p1', 'p2']));
      expect(find.byKey(const ValueKey('ledger-pending-p1')), findsNothing);

      await tester.tap(find.text('撤销'));
      await tester.pumpAndSettle();
      expect(state.saveCalls, hasLength(2));
      expect(
        state.saveCalls.map((e) => '${e['id']}:${e['confirm_status']}').toList(),
        unorderedEquals(<String>['p1:pending', 'p2:pending']),
      );
      expect(find.byKey(const ValueKey('ledger-pending-p1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ledger-pending-p2')), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });
  });

  // -------------------------------------------------------------------------
  // 家庭入口：排序与加号绑定
  // -------------------------------------------------------------------------
  group('家庭入口排序与加号绑定', () {
    testWidgets('FamilyHubPage：编辑入口上下移动并持久化 family_hub_order_v1，入口不丢', (tester) async {
      _useSurface(tester, const Size(400, 1500));
      final state = _FamilyFakeState();
      await tester.pumpWidget(MaterialApp(home: FamilyHubPage(state: state)));
      await tester.pumpAndSettle();

      // 默认顺序：相册 → 聊天 → 共同回忆 → 家庭周报。
      double topOf(String key) => tester.getTopLeft(find.byKey(ValueKey(key))).dx;
      expect(topOf('family-hub-album-entry'), lessThan(topOf('family-hub-chat-entry')));
      expect(topOf('family-hub-chat-entry'), lessThan(topOf('family-hub-memories-entry')));
      expect(topOf('family-hub-memories-entry'), lessThan(topOf('family-hub-weekly-entry')));

      await tester.tap(find.byKey(const ValueKey('family-hub-edit-entries')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-hub-order-sheet')), findsOneWidget);

      // 把「家庭周报」连续上移到最前。
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.byKey(const ValueKey('family-hub-move-up-weekly')));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(const ValueKey('family-hub-order-done')));
      await tester.pumpAndSettle();

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getStringList('family_hub_order_v1'),
        <String>['weekly', 'album', 'chat', 'memories'],
      );
      // 页面顺序随之变化，四个入口仍全部存在。
      expect(topOf('family-hub-weekly-entry'), lessThan(topOf('family-hub-album-entry')));
      for (final key in <String>[
        'family-hub-album-entry',
        'family-hub-chat-entry',
        'family-hub-memories-entry',
        'family-hub-weekly-entry',
      ]) {
        expect(find.byKey(ValueKey(key)), findsOneWidget);
      }

      // 重新进入页面读取已保存顺序。
      await tester.pumpWidget(MaterialApp(home: FamilyHubPage(key: const ValueKey('hub-2'), state: state)));
      await tester.pumpAndSettle();
      expect(topOf('family-hub-weekly-entry'), lessThan(topOf('family-hub-album-entry')));
      expect(tester.takeException(), isNull);
    });

    testWidgets('FamilyHubPage：长按加号弹出其他新增方式', (tester) async {
      _useSurface(tester, const Size(400, 1500));
      final state = _FamilyFakeState();
      await tester.pumpWidget(MaterialApp(home: FamilyHubPage(state: state)));
      await tester.pumpAndSettle();

      await tester.longPress(find.byKey(const ValueKey('family-hub-fab')));
      await tester.pumpAndSettle();
      expect(find.text('其他新增方式'), findsOneWidget);
      expect(find.byKey(const ValueKey('family-hub-quick-add-shopping')), findsOneWidget);
      expect(find.byKey(const ValueKey('family-hub-quick-add-chore')), findsOneWidget);
      expect(find.byKey(const ValueKey('family-hub-quick-add-event')), findsOneWidget);
      expect(find.byKey(const ValueKey('family-hub-quick-add-medication')), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
    });

    testWidgets('FamilyPage：加号按当前展示分区绑定（证件保单默认 / 更多里的订阅），长按保留其他方式', (tester) async {
      _useSurface(tester, const Size(400, 1400));
      final state = _FamilyFakeState();
      await tester.pumpWidget(MaterialApp(home: FamilyPage(state: state)));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('family-fab')), findsOneWidget);
      // v2.3：默认展示证件保单分区 → 加号绑定新增证件/保单；订阅收在「更多」里。
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.text('新增家庭证件/保单提醒'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const ValueKey('family-entry-subs')));
      await tester.tap(find.byKey(const ValueKey('family-entry-subs')));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.text('新增家庭周期订阅'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      await tester.longPress(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      final addSheet = find.byKey(const ValueKey('family-add-sheet'));
      expect(find.text('添加家庭共享事项'), findsOneWidget);
      expect(find.descendant(of: addSheet, matching: find.text('新增周期订阅')), findsOneWidget);
      expect(find.descendant(of: addSheet, matching: find.text('新增证件/保单')), findsOneWidget);
      expect(find.descendant(of: addSheet, matching: find.text('大件资产折旧')), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  // -------------------------------------------------------------------------
  // 账单导入：重复与冲突解释
  // -------------------------------------------------------------------------
  group('账单导入重复/冲突解释', () {
    testWidgets('预览展示查重口径/文件内重复单号/异常行说明；结果卡解释跳过与冲突', (tester) async {
      _useSurface(tester, const Size(400, 2200));
      final state = _ImportFakeState();
      state.importResult = <String, dynamic>{
        'imported': 2,
        'skipped': 2,
        'errors': <dynamic>[
          <String, dynamic>{'row': 6, 'message': '金额格式不正确：abc'},
        ],
        'payment_events': <String, dynamic>{'created': 1, 'skipped': 1},
      };
      await tester.pumpWidget(MaterialApp(home: BillImportPage(state: state)));
      await tester.pumpAndSettle();

      const csv = '''交易时间,交易分类,交易对方,商品说明,收/支,金额(元),交易单号
2026-12-01 12:00:00,餐饮,某餐厅,午餐,支出,25.00,S1
2026-12-02 09:00:00,转账,张三,转账,收入,100.00,S1
2026-12-03 09:00:00,餐饮,某店,晚餐,支出,abc,S3''';
      await tester.enterText(find.byKey(const ValueKey('bill-import-input')), csv);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('bill-import-dedup-rules')), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-import-conflict-explain')), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-import-duplicate-warning')), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-import-errors-hint')), findsOneWidget);
      expect(find.textContaining('金额格式不正确'), findsWidgets);

      await tester.ensureVisible(find.byKey(const ValueKey('bill-import-confirm')));
      await tester.tap(find.byKey(const ValueKey('bill-import-confirm')));
      await tester.pumpAndSettle();

      expect(state.lastCsv, isNotNull);
      expect(find.text('导入 2 条 · 跳过 2 条'), findsOneWidget);
      final skippedHint = tester.widget<Text>(find.byKey(const ValueKey('bill-import-result-skipped-hint'))).data ?? '';
      expect(skippedHint, contains('跳过 2 条'));
      expect(skippedHint, contains('重复项不会再次入账，可在账单列表核对'));
      expect(find.byKey(const ValueKey('bill-import-result-error-hint')), findsOneWidget);
      expect(find.textContaining('第 6 行：金额格式不正确'), findsWidgets);
      expect(find.byKey(const ValueKey('bill-import-result-events')), findsOneWidget);
      final eventHint = tester.widget<Text>(find.byKey(const ValueKey('bill-import-result-events-hint'))).data ?? '';
      expect(eventHint, contains('跳过 1 条'));
      expect(state.syncAllCalls, 1);
      expect(tester.takeException(), isNull);
    });
  });

  // -------------------------------------------------------------------------
  // 公告模板与发布预览
  // -------------------------------------------------------------------------
  group('公告模板与实时预览', () {
    testWidgets('使用模板填充标题/类型/置顶/时间窗并刷新实时预览；已有自定义内容先确认', (tester) async {
      _useSurface(tester, const Size(420, 1000));
      final fake = _AdminFakeService();
      await tester.pumpWidget(MaterialApp(
        home: AdminConsolePage(state: _AdminFakeState(), service: fake),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('admin-tab-announcements')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-announcement-new')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('announcement-templates')), findsOneWidget);

      await tester.ensureVisible(find.byKey(const ValueKey('announcement-template-maintenance')));
      await tester.tap(find.byKey(const ValueKey('announcement-template-maintenance')));
      await tester.pumpAndSettle();

      String fieldText(String key) =>
          tester.widget<TextField>(find.byKey(ValueKey(key))).controller?.text ?? '';
      expect(fieldText('announcement-title'), '系统维护通知');
      expect(fieldText('announcement-body'), contains('系统维护'));
      expect(fieldText('announcement-starts-at'), isNotEmpty);
      expect(fieldText('announcement-ends-at'), isNotEmpty);
      final starts = DateTime.parse(fieldText('announcement-starts-at'));
      final ends = DateTime.parse(fieldText('announcement-ends-at'));
      expect(ends.isAfter(starts), isTrue);
      expect(ends.difference(starts), const Duration(hours: 4));
      expect(
        tester.widget<ChoiceChip>(find.byKey(const ValueKey('announcement-kind-maintenance'))).selected,
        isTrue,
      );
      expect(
        tester.widget<ChoiceChip>(find.byKey(const ValueKey('announcement-display-banner'))).selected,
        isTrue,
      );
      expect(
        tester.widget<SwitchListTile>(find.byKey(const ValueKey('announcement-pinned'))).value,
        isTrue,
      );
      // 实时预览同步更新（标题 + 置顶徽标）。
      final preview = find.byKey(const ValueKey('announcement-preview'));
      expect(find.descendant(of: preview, matching: find.text('系统维护通知')), findsOneWidget);
      expect(find.descendant(of: preview, matching: find.text('置顶')), findsOneWidget);

      // 用户已改标题 → 套用其它模板前先确认，取消则保留原输入。
      await tester.enterText(find.byKey(const ValueKey('announcement-title')), '自定义标题');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('announcement-template-important')));
      await tester.tap(find.byKey(const ValueKey('announcement-template-important')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('announcement-template-confirm-dialog')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('announcement-template-confirm-cancel')));
      await tester.pumpAndSettle();
      expect(fieldText('announcement-title'), '自定义标题');

      // 再次套用并确认 → 字段与预览切换为「重要提醒」模板。
      await tester.tap(find.byKey(const ValueKey('announcement-template-important')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('announcement-template-confirm-apply')));
      await tester.pumpAndSettle();
      expect(fieldText('announcement-title'), '重要提醒');
      expect(
        tester.widget<ChoiceChip>(find.byKey(const ValueKey('announcement-kind-important'))).selected,
        isTrue,
      );
      expect(
        tester.widget<ChoiceChip>(find.byKey(const ValueKey('announcement-display-popup'))).selected,
        isTrue,
      );
      expect(
        tester.widget<SwitchListTile>(find.byKey(const ValueKey('announcement-pinned'))).value,
        isFalse,
      );
      final preview2 = find.byKey(const ValueKey('announcement-preview'));
      expect(find.descendant(of: preview2, matching: find.text('重要提醒')), findsOneWidget);

      // 空白模板清空标题/正文/时间窗（已有内容时同样先确认）。
      await tester.ensureVisible(find.byKey(const ValueKey('announcement-template-blank')));
      await tester.tap(find.byKey(const ValueKey('announcement-template-blank')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('announcement-template-confirm-dialog')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('announcement-template-confirm-apply')));
      await tester.pumpAndSettle();
      expect(fieldText('announcement-title'), isEmpty);
      expect(fieldText('announcement-starts-at'), isEmpty);
      expect(fieldText('announcement-ends-at'), isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  // -------------------------------------------------------------------------
  // 最近自动记账核验（误判标记）
  // -------------------------------------------------------------------------
  group('AutoRecordGuidePage 最近自动记账核验', () {
    testWidgets('展示待确认交易与本机待核对通知，可标记「这不是账单」且不改变自动确认范围', (tester) async {
      _useSurface(tester, const Size(400, 1600));
      final state = _GuideFakeState();
      state.transactions = [_pendingTx(id: 'p1', amount: 28.5)];
      state.paymentReviews = [
        {
          'review_id': 'rv-1',
          'kind': 'transfer',
          'reason': 'unparsed',
          'title': '张三',
          'raw_summary': '[转账] 张三 向你转账 128.50 元 手机号 13800138000',
          'occurred_at': '2026-12-21T10:00:00+08:00',
        },
      ];
      await tester.pumpWidget(MaterialApp(
        home: AutoRecordGuidePage(
          service: _GuideHealthService(),
          now: () => DateTime(2026, 12, 20, 18, 0),
          state: state,
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('guide_recent_reviews')), findsOneWidget);
      expect(find.text('最近自动记账核验'), findsOneWidget);
      expect(find.text('2 笔待核验'), findsOneWidget);
      expect(find.byKey(const ValueKey('guide_recent_tx_p1')), findsOneWidget);
      expect(find.byKey(const ValueKey('guide_recent_review_rv-1')), findsOneWidget);
      // 脱敏摘要：手机号不打码原文不展示。
      expect(find.textContaining('13800138000'), findsNothing);
      expect(find.textContaining('128.50'), findsOneWidget);
      // 自动确认规则说明保持保守（不扩大自动确认范围）。
      expect(find.textContaining('自动确认规则保持不变'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('guide_not_bill_tx_p1')));
      await tester.pumpAndSettle();
      expect(state.rejectedTx, <String>['p1']);
      expect(find.byKey(const ValueKey('guide_recent_tx_p1')), findsNothing);
      expect(find.text('1 笔待核验'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('guide_not_bill_review_rv-1')));
      await tester.pumpAndSettle();
      expect(state.rejectedReviews, <String>['rv-1']);
      expect(find.byKey(const ValueKey('guide_recent_review_rv-1')), findsNothing);
      expect(find.byKey(const ValueKey('guide_recent_reviews_empty')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('无待核验项时给出空态，不报错', (tester) async {
      _useSurface(tester, const Size(400, 1400));
      final state = _GuideFakeState();
      await tester.pumpWidget(MaterialApp(
        home: AutoRecordGuidePage(
          service: _GuideHealthService(),
          now: () => DateTime(2026, 12, 20, 18, 0),
          state: state,
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('guide_recent_reviews')), findsOneWidget);
      expect(find.text('0 笔待核验'), findsOneWidget);
      expect(find.byKey(const ValueKey('guide_recent_reviews_empty')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
