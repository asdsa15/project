import 'package:lifeos_app/pages/today_page.dart';
import 'dart:async';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/leisure_store.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:lifeos_app/services/local_playback.dart';
import 'package:lifeos_app/pages/leisure/music_player_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/pages/reconcile_page.dart';
import 'package:lifeos_app/services/app_state.dart';

class _FakeLedgerState extends AppState {
  _FakeLedgerState() {
    currentMember = <String, dynamic>{
      'id': 'u1',
      'name': '甲',
      'role': 'member',
    };
  }

  @override
  Future<void> syncDuplicateIgnores() async {}

  @override
  Future<void> syncAll() async {}

  @override
  Future<void> saveTransaction(Map<String, dynamic> tx) async {
    final id = tx['id']?.toString();
    final idx = transactions.indexWhere((e) => e['id']?.toString() == id);
    if (idx >= 0) {
      transactions[idx] = {...transactions[idx], ...tx};
    } else {
      transactions.add(Map<String, dynamic>.from(tx));
    }
    notifyListeners();
  }

  @override
  Future<void> deleteItem(String resource, String id) async {
    transactions.removeWhere((e) => e['id']?.toString() == id);
    notifyListeners();
  }
}

Map<String, dynamic> _tx(
  String id,
  double amount, {
  String type = 'expense',
  String note = '',
  String category = '餐饮',
  int isShared = 0,
  String? occurredAt,
  String kind = 'payment',
}) {
  final now = DateTime.now();
  final at =
      occurredAt ??
      DateTime(now.year, now.month, now.day, 12).toUtc().toIso8601String();
  return <String, dynamic>{
    'id': id,
    'owner_id': 'u1',
    'amount': amount,
    'type': type,
    'category': category,
    'note': note.isEmpty ? '账单$id' : note,
    'counterparty': note.isNotEmpty ? note : '商户$id',
    'is_shared': isShared,
    'confirm_status': 'confirmed',
    'source': 'manual',
    'kind': kind,
    'occurred_at': at,
  };
}

class _Audio implements AudioPlayer {
  @override
  LoopMode get loopMode => LoopMode.all;
  @override
  bool get shuffleModeEnabled => false;
  @override
  Duration get duration => const Duration(minutes: 3);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Playback extends ChangeNotifier implements LocalPlayback {
  @override
  final player = _Audio();
  @override
  final current = LeisureMediaItem(
    id: 'demo',
    memberScope: 'u1',
    mediaType: 'music',
    uri: 'file:///demo',
    displayName: '晴朗海岸 · 示例歌手',
    durationMs: 180000,
    updatedAt: 0,
  );
  @override
  final playbackNotice = ValueNotifier<String?>(null);
  @override
  final positionListenable = ValueNotifier(const Duration(seconds: 30));
  @override
  final durationListenable = ValueNotifier(const Duration(minutes: 3));
  @override
  final playingListenable = ValueNotifier(true);
  @override
  bool get timerActive => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class S extends _FakeLedgerState {
  final calls = <String>[];
  void switchToB() {
    currentMember = {'id': 'u2', 'name': '乙'};
    transactions = [];
    notifyListeners();
  }
  @override
  Future<void> confirmTransaction(Map<String, dynamic> t) async {
    calls.add(t['id']);
  }
}

class C extends LifeOsApiClient {
  C() : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'fake');
  final req = Completer<Map<String, dynamic>>();
  @override
  Future<Map<String, dynamic>> getReconcileToday() => req.future;
}

Map<String, dynamic> response(String kind, String title) => {
  'items': [
    {
      'key': 'transaction:a',
      'source_id': 'a',
      'kind': kind,
      'title': title,
      'amount': 20,
      'status': 'needs_me',
      'occurred_at': '2026-12-30T10:00:00Z',
    },
  ],
};

class LC extends LifeOsApiClient {
  LC() : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'fake');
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
  }) async {
    print('PROBE request $scope $type $limit');
    if (scope == 'family' && type == 'all') {
      throw Exception('simulated summary failure');
    }
    return {
      'items': [_tx('fam', 65, isShared: 1)],
      'net_cents': scope == 'all' ? 8500 : 6500,
      'refund_cents': 0,
      'income_cents': 0,
      'family_net_cents': 6500,
      'personal_net_cents': 2000,
      'days': <String, dynamic>{},
      'total_count': 1,
      'has_more': false,
    };
  }
}

class Online extends S {
  @override
  bool get isConfigured => true;
  @override
  final client = LC();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets('accountResponse', (tester) async {
    final s = S(), c = C();
    await tester.pumpWidget(
      MaterialApp(home: ReconcilePage(state: s, client: c)),
    );
    s.switchToB();
    await tester.pump();
    c.req.complete(response('bill_pending', 'memberA_TEST_RECORD'));
    await tester.pumpAndSettle();
    print(
      'PROBE oldAfterSwitch=${find.textContaining("memberA_TEST_RECORD").evaluate().length}',
    );
    expect(find.textContaining('memberA_TEST_RECORD'), findsNothing);
  });
  testWidgets('duplicateBatch', (tester) async {
    tester.view.physicalSize = const Size(390, 1900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final s = S()
      ..transactions = [
        {..._tx('a', 20), 'confirm_status': 'pending'},
        {..._tx('b', 10), 'confirm_status': 'pending'},
        {..._tx('c', 0), 'confirm_status': 'pending'},
      ];
    final c = C()
      ..req.complete(response('duplicate_suspect', 'duplicate_TEST_RECORD'));
    await tester.pumpWidget(
      MaterialApp(home: ReconcilePage(state: s, client: c)),
    );
    await tester.pumpAndSettle();
    print(
      'PROBE duplicateShown=${find.textContaining("duplicate_TEST_RECORD").evaluate().length} missingTextFields=${find.descendant(of: find.byKey(const ValueKey("ledger-pending-c")), matching: find.byType(TextField)).evaluate().length}',
    );
    await tester.tap(find.byKey(const ValueKey('ledger-confirm-all-pending')));
    await tester.pumpAndSettle();
    print('PROBE batchCalls=${s.calls}');
    await tester.pump(const Duration(seconds: 5));
    expect(s.calls, ['b']);
  });
  testWidgets('netBalance', (tester) async {
    final state = _FakeLedgerState()
      ..transactions = [
        _tx('a', 80, note: '家庭采购', isShared: 1),
        _tx('b', 20, note: '个人午餐'),
        _tx('c', 15, note: '退款到账', isShared: 1, type: 'income', kind: 'refund'),
        _tx('d', 100, note: '信用卡还款', kind: 'transfer'),
        {..._tx('e', 30), 'confirm_status': 'pending'},
        _tx('f', 8000, note: '工资', type: 'income'),
      ];
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(home: ActionPage(state: state, initialTab: 1)),
    );
    await tester.pumpAndSettle();
    expect(find.text('¥85.00'), findsOneWidget);
    expect(find.text('¥65.00'), findsOneWidget);
    await tester.tap(find.text('收支分析 ›'));
    await tester.pumpAndSettle();
    final value = tester
        .widget<Text>(find.byKey(const ValueKey('ledger-month-balance')))
        .data;
    print('PROBE balance=$value');
    expect(value!.replaceAll(',', ''), '+¥7915.00');
  });
  testWidgets('filterCache', (tester) async {
    final s = Online()..transactions = [_tx('fam', 65, isShared: 1), _tx('per', 20)];
    tester.view.physicalSize = const Size(390, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(home: ActionPage(state: s, initialTab: 1)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('收支分析 ›'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ledger-filter-expense')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ledger-scope-family')));
    await tester.pumpAndSettle();
    print(
      'PROBE stale85=${find.text("¥85.00").evaluate().length} family65=${find.text("¥65.00").evaluate().length}',
    );
    expect(find.text('¥85.00'), findsNothing);
  });
  testWidgets('homeEdge', (tester) async {
    final s = S()..transactions = [{..._tx('a', 20), 'confirm_status': 'pending'}];
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TodayPage(
            state: s,
            onOpenSettings: () {},
            onOpenFamily: () {},
            onOpenDrawer: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final target = find.byKey(const ValueKey('home_attention_strip_pending'));
    final box = tester.getRect(target);
    await tester.tapAt(box.centerLeft + const Offset(8, 0));
    await tester.pumpAndSettle();
    print(
      'PROBE edge $box visible=${find.byKey(const ValueKey("ledger-pending-a")).evaluate().length}',
    );
    expect(find.byKey(const ValueKey('ledger-pending-a')), findsOneWidget);
  });
  testWidgets('vinyl', (tester) async {
    final p = _Playback();
    await tester.pumpWidget(MaterialApp(home: MusicPlayerPage(state: S(), playback: p)));
    await tester.pump(const Duration(milliseconds: 200));
    double rot() => tester
        .widget<RotationTransition>(
          find.byKey(const ValueKey('music_player_vinyl_rotor')),
        )
        .turns
        .value;
    double x = rot();
    await tester.pump(const Duration(seconds: 1));
    double y = rot();
    p.playingListenable.value = false;
    await tester.pump(const Duration(seconds: 1));
    double z = rot();
    print('PROBE spin=$x,$y,$z');
    expect(y, greaterThan(x));
    expect(z, y);
  });
}
