import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/reconcile_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/duplicate_fingerprint.dart';
import 'package:lifeos_app/utils/reconcile_ignored_duplicates.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _tx({
  required String id,
  required String occurredAt,
  Object? amount = 12.5,
  String? counterparty = '瑞幸咖啡',
  String? note,
  String? category,
  String? ownerId = 'm1',
  String type = 'expense',
}) {
  return <String, dynamic>{
    'id': id,
    'owner_id': ?ownerId,
    'type': type,
    'amount': amount,
    'occurred_at': occurredAt,
    'counterparty': counterparty,
    'note': note,
    'category': category,
  };
}

String _fp(Map<String, dynamic> tx, {String fallbackOwnerId = 'm1'}) =>
    duplicateContentFingerprintOfTx(tx, fallbackOwnerId: fallbackOwnerId);

void main() {
  group('ignoredDuplicateEntries（已忽略疑似重复投影）', () {
    test('未忽略任何指纹：返回空列表', () {
      final first = _tx(id: 't1', occurredAt: '2026-12-20T09:00:00.000');
      expect(
        ignoredDuplicateEntries(<Map<String, dynamic>>[first], <String>{}),
        isEmpty,
      );
    });

    test('指纹匹配账单：保留标题/金额/时间/ID，用于说明与取消忽略', () {
      final first = _tx(id: 't1', occurredAt: '2026-12-20T09:00:00.000');
      final later = _tx(
        id: 't2',
        occurredAt: '2026-12-20T09:03:00.000',
        amount: 12.5,
      );
      final fp = _fp(later);

      final entries = ignoredDuplicateEntries(
        <Map<String, dynamic>>[first, later],
        <String>{fp},
      );

      expect(entries, hasLength(1));
      final e = entries.single;
      expect(e.fingerprint, fp);
      expect(e.hasTransaction, isTrue);
      expect(e.transactionId, 't2');
      expect(e.title, '瑞幸咖啡');
      expect(e.amount, 12.5);
      expect(e.occurredAt, '2026-12-20T09:03:00.000');
    });

    test('缺失的账单：仍列出已忽略记录，不假装有账单，也不可取消后卡死', () {
      const fp = 'v1|m1|expense|1250|29000000|已删除商户';
      final entries = ignoredDuplicateEntries(
        const <Map<String, dynamic>>[],
        <String>{fp},
      );

      expect(entries, hasLength(1));
      final e = entries.single;
      expect(e.fingerprint, fp);
      expect(e.hasTransaction, isFalse);
      expect(e.transactionId, '');
      expect(e.title, '已忽略的重复记录');
      expect(e.amount, isNull);
      expect(e.occurredAt, '');
    });

    test('同一指纹匹配多笔账单时只取第一笔，避免重复渲染', () {
      final first = _tx(id: 't1', occurredAt: '2026-12-20T09:00:00.000');
      final second = _tx(id: 't2', occurredAt: '2026-12-20T09:00:00.000');
      final fp = _fp(first);
      expect(_fp(second), fp);

      final entries = ignoredDuplicateEntries(
        <Map<String, dynamic>>[first, second],
        <String>{fp},
      );

      expect(entries, hasLength(1));
      expect(entries.single.transactionId, 't1');
    });

    test('排序：有账单的按发生时间倒序在前，孤儿忽略记录排在后', () {
      final morning = _tx(id: 't1', occurredAt: '2026-12-20T09:00:00.000');
      final noon = _tx(id: 't2', occurredAt: '2026-12-20T12:00:00.000');
      const orphan = 'v1|m1|expense|880|29000000|不存在';
      final fpMorning = _fp(morning);
      final fpNoon = _fp(noon);

      final entries = ignoredDuplicateEntries(
        <Map<String, dynamic>>[morning, noon],
        <String>{orphan, fpMorning, fpNoon},
      );

      expect(entries.map((e) => e.transactionId), <String>['t2', 't1', '']);
      expect(entries.last.fingerprint, orphan);
    });

    test('账单缺少 owner_id 时用当前成员兜底匹配服务端指纹', () {
      final noOwner = _tx(
        id: 't9',
        occurredAt: '2026-12-20T09:00:00.000',
        ownerId: null,
      );
      final fp = _fp(noOwner, fallbackOwnerId: 'm1');

      final matched = ignoredDuplicateEntries(
        <Map<String, dynamic>>[noOwner],
        <String>{fp},
        fallbackOwnerId: 'm1',
      );
      final otherMember = ignoredDuplicateEntries(
        <Map<String, dynamic>>[noOwner],
        <String>{fp},
        fallbackOwnerId: 'm2',
      );

      expect(matched.single.hasTransaction, isTrue);
      expect(otherMember.single.hasTransaction, isFalse);
    });

    test('标题回退：交易对方为空时用备注/分类；金额可解析字符串', () {
      final noteOnly = _tx(
        id: 't1',
        occurredAt: '2026-12-20T09:00:00.000',
        counterparty: '  ',
        note: '客户午餐',
        category: '餐饮',
        amount: 88,
      );
      final categoryOnly = _tx(
        id: 't2',
        occurredAt: '2026-12-20T10:00:00.000',
        counterparty: '',
        note: null,
        category: '交通',
        amount: '8.5',
      );
      final entries = ignoredDuplicateEntries(
        <Map<String, dynamic>>[noteOnly, categoryOnly],
        <String>{_fp(noteOnly), _fp(categoryOnly)},
      );

      final byId = {for (final e in entries) e.transactionId: e};
      expect(byId['t1']!.title, '客户午餐');
      expect(byId['t1']!.amount, 88.0);
      expect(byId['t2']!.title, '交通');
      expect(byId['t2']!.amount, 8.5);
    });
  });

  group('ReconcilePage 取消忽略（疑似重复）', () {
    testWidgets('点取消忽略：DELETE 成功后忽略记录消失，疑似重复提醒回到列表', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tester.view.physicalSize = const Size(900, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final first = _tx(id: 't1', occurredAt: '2026-12-20T09:00:00.000');
      final later = _tx(id: 't2', occurredAt: '2026-12-20T09:03:00.000');
      final fp = _fp(later);
      final client = _IgnoreTestClient(<String>{fp});
      final state = _IgnoreTestState(
        client: client,
        transactions: <Map<String, dynamic>>[first, later],
        ignored: <String>{fp},
      );
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(colorSchemeSeed: const Color(0xFF2563EB)),
          home: ReconcilePage(state: state, client: client),
        ),
      );
      await tester.pumpAndSettle();

      // 已忽略记录在页面上有说明 + 取消忽略按钮，且不会删除/合并账单的说明可见。
      expect(
        find.byKey(const Key('reconcile_ignored_duplicates_header')),
        findsOneWidget,
      );
      expect(find.textContaining('不会删除或合并任何一笔账单'), findsOneWidget);
      expect(find.textContaining('两条账单都还在'), findsOneWidget);
      expect(find.byKey(ValueKey('reconcile_unignore_$fp')), findsOneWidget);
      expect(find.text('疑似重复：瑞幸咖啡'), findsNothing);

      await tester.tap(find.byKey(ValueKey('reconcile_unignore_$fp')));
      await tester.pumpAndSettle();

      expect(client.removeCalls, <List<String>>[
        <String>[fp],
      ]);
      expect(state.ignoredDuplicateFingerprints, isEmpty);
      expect(state.transactions, hasLength(2), reason: '取消忽略不删除任何账单');
      expect(
        find.byKey(const Key('reconcile_ignored_duplicates_header')),
        findsNothing,
      );
      expect(find.byKey(Key('reconcile_unignore_$fp')), findsNothing);
      // 刷新后服务端不再忽略该指纹，疑似重复卡重新出现。
      expect(client.reconcileCalls, 2);
      expect(find.text('疑似重复：瑞幸咖啡'), findsOneWidget);
      expect(find.text('已取消忽略，疑似重复提醒已恢复'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    });

    testWidgets('取消失败：保留已忽略状态与说明，提示原因，重试成功后可恢复', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tester.view.physicalSize = const Size(900, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final first = _tx(id: 't1', occurredAt: '2026-12-20T09:00:00.000');
      final later = _tx(id: 't2', occurredAt: '2026-12-20T09:03:00.000');
      final fp = _fp(later);
      final client = _IgnoreTestClient(<String>{
        fp,
      }, removeError: ApiException(503, '服务暂时不可用，请稍后重试', code: 'internal'));
      final state = _IgnoreTestState(
        client: client,
        transactions: <Map<String, dynamic>>[first, later],
        ignored: <String>{fp},
      );
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(colorSchemeSeed: const Color(0xFF2563EB)),
          home: ReconcilePage(state: state, client: client),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(ValueKey('reconcile_unignore_$fp')));
      await tester.pumpAndSettle();

      expect(client.removeCalls, hasLength(1));
      expect(state.ignoredDuplicateFingerprints, <String>{fp});
      expect(state.transactions, hasLength(2));
      expect(
        find.byKey(const Key('reconcile_ignored_duplicates_header')),
        findsOneWidget,
      );
      expect(find.byKey(ValueKey('reconcile_unignore_$fp')), findsOneWidget);
      expect(find.text('取消忽略失败：服务暂时不可用，请稍后重试'), findsOneWidget);
      expect(client.reconcileCalls, 1, reason: '取消失败不触发刷新，不丢当前列表');

      // 错误消失后重试：成功恢复提醒。
      client.removeError = null;
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('reconcile_unignore_$fp')));
      await tester.pumpAndSettle();

      expect(client.removeCalls, hasLength(2));
      expect(state.ignoredDuplicateFingerprints, isEmpty);
      expect(
        find.byKey(const Key('reconcile_ignored_duplicates_header')),
        findsNothing,
      );
      expect(find.text('疑似重复：瑞幸咖啡'), findsOneWidget);
      expect(find.text('已取消忽略，疑似重复提醒已恢复'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    });

    testWidgets('账单已不在本机的忽略记录：仍能取消忽略，不要求匹配到账单', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tester.view.physicalSize = const Size(900, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      const orphanFp = 'v1|m1|expense|1250|29000000|已删除商户';
      final client = _IgnoreTestClient(<String>{orphanFp});
      final state = _IgnoreTestState(
        client: client,
        transactions: const <Map<String, dynamic>>[],
        ignored: <String>{orphanFp},
      );
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(colorSchemeSeed: const Color(0xFF2563EB)),
          home: ReconcilePage(state: state, client: client),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('已忽略的重复记录'), findsOneWidget);
      expect(find.textContaining('可能已删除或尚未同步'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('reconcile_unignore_$orphanFp')),
      );
      await tester.pumpAndSettle();

      expect(client.removeCalls, <List<String>>[
        <String>[orphanFp],
      ]);
      expect(state.ignoredDuplicateFingerprints, isEmpty);
      expect(find.text('已忽略的重复记录'), findsNothing);
      expect(
        find.byKey(const Key('reconcile_ignored_duplicates_header')),
        findsNothing,
      );
      expect(find.text('已取消忽略，疑似重复提醒已恢复'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    });

    testWidgets('保留两笔 → 已忽略说明 → 取消忽略 → 疑似重复卡重新出现', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tester.view.physicalSize = const Size(900, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final first = _tx(id: 't1', occurredAt: '2026-12-20T09:00:00.000');
      final later = _tx(id: 't2', occurredAt: '2026-12-20T09:03:00.000');
      final fp = _fp(later);
      final client = _IgnoreTestClient(<String>{});
      final state = _IgnoreTestState(
        client: client,
        transactions: <Map<String, dynamic>>[first, later],
        ignored: <String>{},
      );
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(colorSchemeSeed: const Color(0xFF2563EB)),
          home: ReconcilePage(state: state, client: client),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('疑似重复：瑞幸咖啡'), findsOneWidget);
      expect(
        find.byKey(const Key('reconcile_ignored_duplicates_header')),
        findsNothing,
      );

      // 保留两笔：写服务端忽略指纹，本页暂存隐藏该提醒，并出现已忽略说明。
      await tester.tap(
        find.byKey(const Key('reconcile_act_keep_transaction:t2')),
      );
      await tester.pumpAndSettle();
      expect(client.addCalls, <List<String>>[
        <String>[fp],
      ]);
      expect(state.ignoredDuplicateFingerprints, <String>{fp});
      expect(find.text('疑似重复：瑞幸咖啡'), findsNothing);
      expect(
        find.byKey(const Key('reconcile_ignored_duplicates_header')),
        findsOneWidget,
      );
      expect(find.textContaining('之前选择了保留两笔'), findsOneWidget);
      expect(find.textContaining('不会删除或合并任何一笔账单'), findsOneWidget);
      expect(state.transactions, hasLength(2), reason: '保留两笔不会删除账单');

      // 取消忽略：清掉本次会话暂存隐藏，刷新后疑似重复卡重新出现。
      await tester.tap(find.byKey(ValueKey('reconcile_unignore_$fp')));
      await tester.pumpAndSettle();
      expect(client.removeCalls, <List<String>>[
        <String>[fp],
      ]);
      expect(state.ignoredDuplicateFingerprints, isEmpty);
      expect(state.transactions, hasLength(2));
      expect(find.text('疑似重复：瑞幸咖啡'), findsOneWidget);
      expect(
        find.byKey(const Key('reconcile_act_keep_transaction:t2')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('reconcile_ignored_duplicates_header')),
        findsNothing,
      );
      expect(find.text('已取消忽略，疑似重复提醒已恢复'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    });
  });
}

/// 假 API 客户端：同步列表按「服务端已忽略指纹」返回疑似重复卡，DELETE 只改这份假服务端状态。
class _IgnoreTestClient extends LifeOsApiClient {
  _IgnoreTestClient(this.serverIgnores, {this.removeError})
    : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  final Set<String> serverIgnores;
  Object? removeError;
  final List<List<String>> addCalls = <List<String>>[];
  final List<List<String>> removeCalls = <List<String>>[];
  int reconcileCalls = 0;

  @override
  Future<Map<String, dynamic>> getReconcileToday() async {
    reconcileCalls++;
    final ignored = serverIgnores.contains(
      duplicateContentFingerprintOfTx(
        _tx(id: 't2', occurredAt: '2026-12-20T09:03:00.000'),
        fallbackOwnerId: 'm1',
      ),
    );
    return <String, dynamic>{
      'date': '2026-12-20',
      'items': ignored
          ? <dynamic>[]
          : <dynamic>[
              <String, dynamic>{
                'key': 'transaction:t2',
                'kind': 'duplicate_suspect',
                'title': '疑似重复：瑞幸咖啡',
                'amount': 12.5,
                'occurred_at': '2026-12-20T09:03:00.000',
                'status': 'needs_me',
                'source_id': 't2',
                'detail': '疑似重复：瑞幸咖啡',
              },
            ],
      'needs_me_count': ignored ? 0 : 1,
      'retrying_count': 0,
    };
  }

  @override
  Future<List<String>> addDuplicateIgnores(List<String> fingerprints) async {
    addCalls.add(List<String>.from(fingerprints));
    serverIgnores.addAll(fingerprints);
    final all = serverIgnores.toList()..sort();
    return all;
  }

  @override
  Future<List<String>> removeDuplicateIgnores(List<String> fingerprints) async {
    removeCalls.add(List<String>.from(fingerprints));
    final error = removeError;
    if (error != null) throw error;
    serverIgnores.removeAll(fingerprints);
    final rest = serverIgnores.toList()..sort();
    return rest;
  }
}

/// 假 AppState：只提供账单、忽略集合与当前成员；取消忽略走真实 AppState 逻辑。
class _IgnoreTestState extends AppState {
  _IgnoreTestState({
    required this.client,
    required List<Map<String, dynamic>> transactions,
    required Set<String> ignored,
  }) {
    currentMember = <String, dynamic>{
      'id': 'm1',
      'name': '小明',
      'role': 'admin',
    };
    this.transactions = transactions;
    ignoredDuplicateFingerprints.addAll(ignored);
  }

  @override
  final LifeOsApiClient client;

  @override
  bool get isConfigured => true;

  @override
  Future<void> syncDuplicateIgnores() async {}

  @override
  Future<void> syncResource(String resource) async {}
}
