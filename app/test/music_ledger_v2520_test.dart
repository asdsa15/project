import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:lifeos_app/services/local_playback.dart';
import 'package:lifeos_app/services/leisure_remote_service.dart';
import 'package:lifeos_app/widgets/leisure/synced_lyrics_view.dart';
import 'package:lifeos_app/pages/leisure/music_player_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/pages/ledger_date_page.dart';
import 'package:lifeos_app/pages/ledger_search_page.dart';
import 'package:lifeos_app/pages/leisure/music_library_page.dart';
import 'package:lifeos_app/pages/leisure/music_search_page.dart';
import 'package:lifeos_app/pages/reconcile_page.dart';
import 'package:lifeos_app/pages/txn_detail_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/leisure_store.dart';
import 'package:lifeos_app/utils/ledger_search_query.dart';
import 'package:lifeos_app/utils/reconcile_merge.dart';
import 'package:lifeos_app/widgets/leisure/music_atmosphere_background.dart';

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

class _Discovery extends LeisureRemoteService {
  _Discovery(super.client);
  final tracks = List.generate(
    4,
    (i) => LeisureRemoteTrack(
      id: 'demo$i',
      title: ['海岸', '夜行', '午后', '晴空'][i],
      artist: '示例歌手',
      album: '',
      durationSec: 180,
      streamUrl: '/api/leisure/music/stream/demo$i',
      provider: 'test',
    ),
  );
  @override
  Future<({List<MusicChartGroup> charts, List<String> hotKeywords})>
  fetchMusicCharts({bool refresh = false}) async => (
    charts: [
      for (final title in ['热歌榜', '飙升榜', '怀旧精选'])
        MusicChartGroup(id: title, title: title, subtitle: '测试', items: tracks),
    ],
    hotKeywords: <String>[],
  );
  @override
  Future<
    ({
      String scene,
      String title,
      String subtitle,
      List<LeisureRemoteTrack> items,
    })
  >
  fetchRecommendations({bool refresh = false}) async =>
      (scene: 'demo', title: '午后轻听', subtitle: '最近常听', items: tracks);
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

void main() {
  testWidgets('发现榜单预览与播放器切换不移动标题', (tester) async {
    final state = _FakeLedgerState();
    final db = LeisureDatabase.memory();
    addTearDown(db.close);
    for (final size in [const Size(360, 800), const Size(320, 640)]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final scale = size.width == 320 ? 1.3 : 1.0;
      Widget surface(Widget page) => MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: page,
      );
      await tester.pumpWidget(
        surface(
          MusicLibraryPage(
            state: state,
            db: db,
            discoveryService: _Discovery(state.client),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('library_recommend_play_btn')),
        findsOneWidget,
      );
      await tester.scrollUntilVisible(
        find.text('热歌榜'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.text('热歌榜'));
      await tester.pumpAndSettle();
      expect(find.text('热歌榜'), findsOneWidget);
      await tester.tap(find.text('热歌榜'));
      await tester.pumpAndSettle();
      expect(find.text('晴空'), findsWidgets);
      Navigator.of(tester.element(find.text('晴空').first)).pop();
      await tester.pumpAndSettle();
      final playback = _Playback();
      await tester.pumpWidget(
        surface(MusicPlayerPage(state: state, playback: playback)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      final title = find.byKey(const ValueKey('music_player_title'));
      final before = tester.getRect(title);
      expect(find.byType(SyncedLyricsView), findsNothing);
      await tester.tap(find.byKey(const ValueKey('music_player_cover_card')));
      await tester.pump();
      expect(find.byType(SyncedLyricsView), findsOneWidget);
      expect(tester.getRect(title), before);
      await tester.tap(find.text('歌词 · 封面'));
      await tester.pump();
      expect(find.byType(SyncedLyricsView), findsNothing);
      expect(tester.takeException(), isNull);
    }
  });
  testWidgets('净支出按归属隔离，收入与还款不影响消费', (tester) async {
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
    expect(find.text('¥20.00'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ledger-scope-family')));
    await tester.pumpAndSettle();
    expect(find.text('¥65.00'), findsNWidgets(2));
    await tester.tap(find.byTooltip('隐藏汇总金额'));
    await tester.pumpAndSettle();
    // 隐藏开关同时遮住汇总（4 处）、日小计（1 处）和明细行（2 笔家庭账单）
    expect(find.text('••••'), findsNWidgets(7));
    expect(find.text('-¥80.00'), findsNothing);
    expect(find.text('+¥15.00'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  group('账本查询解析（精确金额 / 区间 / 模糊 / 归属）', () {
    test('纯数字匹配精确金额分位，不误伤相邻小数', () {
      final spec = parseLedgerQuery('186.6');
      expect(spec.exactAmount, 186.6);
      expect(ledgerMatchesQuerySpec(_tx('a', 186.60), spec), isTrue);
      expect(ledgerMatchesQuerySpec(_tx('b', 186.61), spec), isFalse);
      final intSpec = parseLedgerQuery('18');
      expect(ledgerMatchesQuerySpec(_tx('c', 18), intSpec), isTrue);
      expect(ledgerMatchesQuerySpec(_tx('d', 180), intSpec), isFalse);
      expect(
        ledgerMatchesQuerySpec(_tx('e', -18), intSpec),
        isTrue,
        reason: '按 ABS(amount) 匹配',
      );
    });

    test('区间支持 - 与 ~ 分隔并按 ABS(amount) BETWEEN', () {
      final s1 = parseLedgerQuery('100-250');
      final s2 = parseLedgerQuery('100~250');
      for (final spec in [s1, s2]) {
        expect(spec.minAmount, 100);
        expect(spec.maxAmount, 250);
        expect(ledgerMatchesQuerySpec(_tx('a', 100), spec), isTrue);
        expect(ledgerMatchesQuerySpec(_tx('b', 250), spec), isTrue);
        expect(ledgerMatchesQuerySpec(_tx('c', 99.99), spec), isFalse);
        expect(ledgerMatchesQuerySpec(_tx('d', 251), spec), isFalse);
      }
    });

    test('名称/商户/备注/分类模糊与家庭个人归属过滤', () {
      final spec = parseLedgerQuery('永辉');
      final txA = _tx('a', 88, note: '永辉超市采购', isShared: 1);
      final txB = _tx('b', 88, note: '瑞幸咖啡', isShared: 0);
      expect(ledgerMatchesQuerySpec(txA, spec), isTrue);
      expect(ledgerMatchesQuerySpec(txA, spec, scope: 'personal'), isFalse);
      expect(ledgerMatchesQuerySpec(txB, spec, scope: 'family'), isFalse);
      expect(
        ledgerMatchesQuerySpec(
          _tx('r', 20, kind: 'refund', category: '退款'),
          parseLedgerQuery('退款'),
        ),
        isTrue,
      );
    });
  });

  group('Phase 2 账号隔离：离线 outbox 不串账', () {
    test('mergeReconcile 过滤属于其他成员的 outbox 条目', () {
      final entries = [
        <String, dynamic>{
          'op': 'upsert',
          'resource': 'transactions',
          'id': 'o1',
          'status': 'failed',
          'payload': {'owner_id': 'u2', 'note': '乙的账单'},
        },
        <String, dynamic>{
          'op': 'upsert',
          'resource': 'transactions',
          'id': 'o2',
          'status': 'failed',
          'payload': {'owner_id': 'u1', 'note': '甲的账单'},
        },
      ];
      final r1 = mergeReconcile(outboxEntries: entries, currentMemberId: 'u1');
      expect(r1.needsMe, hasLength(1));
      expect(r1.needsMe.single.sourceId, 'o2');
      final r2 = mergeReconcile(outboxEntries: entries, currentMemberId: 'u2');
      expect(r2.needsMe.single.sourceId, 'o1');
    });
  });

  group('音乐分享清洗与内置兜底图', () {
    test('分享文案剥离 URL 取有效歌名', () {
      expect(
        extractSongQueryFromShare(
          '分享歌名：\nhttps://v.douyin.com/abc/  \n晴天 - 周杰伦',
        ),
        '分享歌名：',
      );
      expect(
        extractSongQueryFromShare('https://example.com\n《海阔天空》 - Beyond'),
        '《海阔天空》 - Beyond',
      );
      expect(kMusicFallbackPresets, hasLength(3));
      expect(
        musicFallbackForKey('track1').assetPath,
        startsWith('assets/music/'),
      );
      expect(musicFallbackByHour(22).id, 'music_bg_night');
    });

    testWidgets('3 张兜底氛围图资产已打包可读取', (tester) async {
      final bundle = rootBundle;
      for (final p in kMusicFallbackPresets) {
        final data = await bundle.load(p.assetPath);
        expect(data.lengthInBytes, greaterThan(10000));
      }
    });
  });

  group('Phase 1 主账本两行顶栏与跳转', () {
    Future<void> pumpLedger(
      WidgetTester tester,
      _FakeLedgerState state, {
      double width = 360,
      double height = 1800,
    }) async {
      tester.view.physicalSize = Size(width, height);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(home: ActionPage(state: state, initialTab: 1)),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('窄屏 12/01–12/29 自定义区间顶栏全员单行不折行，归属切换生效', (tester) async {
      final state = _FakeLedgerState();
      final now = DateTime(2026,12,15);
      state.transactions = [
        _tx(
          't1',
          50,
          note: '家庭采购',
          isShared: 1,
          occurredAt: DateTime(
            now.year,
            now.month,
            now.day,
            10,
          ).toUtc().toIso8601String(),
        ),
        _tx(
          't2',
          30,
          note: '个人午餐',
          isShared: 0,
          occurredAt: DateTime(
            now.year,
            now.month,
            now.day,
            11,
          ).toUtc().toIso8601String(),
        ),
      ];
      await pumpLedger(tester, state, width: 340);

      expect(
        find.byKey(const ValueKey('ledger-period-capsule')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ledger-header-search')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ledger-header-reconcile')),
        findsOneWidget,
      );
      expect(find.text('账本'), findsWidgets);
      expect(tester.takeException(), isNull);

      // 通过周期胶囊跳转日期页并返回自定义区间
      await tester.tap(find.byKey(const ValueKey('ledger-period-capsule')));
      await tester.pumpAndSettle();
      expect(find.byType(LedgerDatePage), findsOneWidget);
      final nav = tester.state<NavigatorState>(find.byType(Navigator).last);
      nav.pop(
        LedgerDateSelection(
          mode: 'custom',
          anchor: DateTime(2026, 12, 1),
          range: DateTimeRange(
            start: DateTime(2026, 12, 1),
            end: DateTime(2026, 12, 29),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final capsuleText = find.descendant(
        of: find.byKey(const ValueKey('ledger-period-capsule')),
        matching: find.byType(Text),
      );
      final widget = tester.widget<Text>(capsuleText);
      expect(widget.data, '12/01–12/29 ▾');
      expect(widget.maxLines, 1);
      expect(widget.softWrap, isFalse);
      expect(
        tester.getSize(capsuleText).height,
        lessThan(24),
        reason: '12/01–12/29 不得竖排折行',
      );

      // 切到家庭公账只显示 is_shared=1 的记录
      await tester.tap(find.byKey(const ValueKey('ledger-scope-family')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ledger-tx-t1')), findsOneWidget);
      expect(find.byKey(const ValueKey('ledger-tx-t2')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('ledger-scope-personal')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ledger-tx-t1')), findsNothing);
      expect(find.byKey(const ValueKey('ledger-tx-t2')), findsOneWidget);
    });

    testWidgets('30 条分页窗口、滚动/按钮续拉与点击进账目详情页', (tester) async {
      final state = _FakeLedgerState();
      final now = DateTime.now();
      final base = DateTime(now.year, now.month, now.day, 6).toUtc();
      state.transactions = [
        for (var i = 0; i < 45; i++)
          _tx(
            'tx$i',
            10 + i.toDouble(),
            note: '流水$i',
            occurredAt: base.subtract(Duration(minutes: i)).toIso8601String(),
          ),
      ];
      await pumpLedger(tester, state, width: 400, height: 3400);
      expect(find.byKey(const ValueKey('ledger-tx-tx0')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('ledger-tx-tx35')),
        findsNothing,
        reason: '首屏只构建前 30 条窗口内流水',
      );

      // 点击第一条进账目详情页而非直接弹编辑框
      await tester.tap(find.byKey(const ValueKey('ledger-tx-tx0')));
      await tester.pumpAndSettle();
      expect(find.byType(TxnDetailPage), findsOneWidget);
      expect(find.text('账目详情'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('txn_detail_toggle_scope')),
        findsOneWidget,
      );
      await tester.pageBack();
      await tester.pumpAndSettle();

      final moreBtn = find.byKey(const ValueKey('ledger-load-more'));
      expect(moreBtn, findsOneWidget);
      await tester.ensureVisible(moreBtn);
      await tester.pumpAndSettle();
      await tester.tap(moreBtn);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('ledger-tx-tx35')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byKey(const ValueKey('ledger-tx-tx35')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('账单搜索页：精确金额与区间命中、进详情返回保留筛选条件', (tester) async {
      final state = _FakeLedgerState();
      state.transactions = [
        _tx('s1', 186.6, note: '永辉超市'),
        _tx('s2', 18, note: '地铁票'),
        _tx('s3', 250, note: '加油'),
        _tx('s4', 20, note: '咖啡'),
      ];
      tester.view.physicalSize = const Size(400, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(home: LedgerSearchPage(state: state, useRemote: false)),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('ledger_search_input')),
        '186.6',
      );
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('ledger_search_item_s1')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('ledger_search_item_s4')), findsNothing);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('ledger_search_summary')))
            .data,
        contains('命中 1 笔'),
      );

      await tester.enterText(
        find.byKey(const ValueKey('ledger_search_input')),
        '100-250',
      );
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('ledger_search_item_s1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ledger_search_item_s3')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('ledger_search_item_s2')), findsNothing);

      // 叠加金额段 ¥50以下 后无命中，再切回全部金额
      await tester.tap(
        find.byKey(const ValueKey('ledger_search_band_under50')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('命中 0 笔'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ledger_search_band_all')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('ledger_search_item_s1')));
      await tester.pumpAndSettle();
      expect(find.byType(TxnDetailPage), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(LedgerSearchPage), findsOneWidget);
      final inputField = tester.widget<TextField>(
        find.byKey(const ValueKey('ledger_search_input')),
      );
      expect(inputField.controller!.text, '100-250');
      expect(
        find.byKey(const ValueKey('ledger_search_item_s3')),
        findsOneWidget,
        reason: '返回后筛选条件不丢',
      );
    });
  });

  group('音乐页面 Phase 3/4 结构', () {
    testWidgets('曲库三段切换与统一三通道歌单导入弹窗', (tester) async {
      final db = LeisureDatabase.memory();
      addTearDown(db.close);
      final state = _FakeLedgerState();
      await tester.pumpWidget(
        MaterialApp(
          home: MusicLibraryPage(state: state, db: db),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('music_home_tab_0')), findsOneWidget);
      expect(find.byKey(const ValueKey('music_home_tab_1')), findsOneWidget);
      expect(find.byKey(const ValueKey('music_home_tab_2')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('music_home_tab_1')));
      await tester.pumpAndSettle();
      expect(find.text('我的专属曲库'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('music_home_tab_2')));
      await tester.pumpAndSettle();
      expect(find.text('家庭共享歌单'), findsOneWidget);
      expect(find.text('我的歌单'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('music_import_playlist_btn')));
      await tester.pumpAndSettle();
      expect(find.text('链接直导'), findsOneWidget);
      expect(find.text('纯文本'), findsOneWidget);
      expect(find.text('截图识别'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('服务端未配置识曲 Key 时隐藏识曲按钮', (tester) async {
      final state = _FakeLedgerState();
      await tester.pumpWidget(MaterialApp(home: MusicSearchPage(state: state)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('music_recognize_btn')), findsNothing);
      expect(
        find.byKey(const ValueKey('music_search_page_input')),
        findsOneWidget,
      );
    });

    testWidgets('点待核对直达 ReconcilePage：仅本机通知时不显示暂无待确认流水', (tester) async {
      final state = _FakeLedgerState();
      state.paymentReviews = <Map<String, dynamic>>[
        <String, dynamic>{
          'review_id': 'rev-local-1',
          'member_id': 'u1',
          'title': '星巴克咖啡',
          'amount': 32.0,
          'direction': 'expense',
          'reason': 'local_notice',
          'channel': '微信支付',
          'occurred_at': '2026-12-30T04:00:00.000Z',
        },
      ];
      await tester.pumpWidget(
        MaterialApp(
          home: ActionPage(state: state, initialTab: 1),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('待核对 1'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('ledger-reconcile-entry')));
      await tester.pumpAndSettle();
      expect(find.byType(ReconcilePage), findsOneWidget);
      expect(find.text('星巴克咖啡'), findsOneWidget);
      expect(find.text('暂无待确认流水'), findsNothing);
      expect(find.text('全部日期'), findsOneWidget);
    });

    testWidgets('全屏播放器无封面采用抽象唱片纹理占位：不写 LOCAL、不重复歌名', (tester) async {
      final state = _FakeLedgerState();
      final playback = _Playback();
      await tester.pumpWidget(
        MaterialApp(
          home: MusicPlayerPage(state: state, playback: playback),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byKey(const ValueKey('music_player_vinyl_placeholder')),
        findsOneWidget,
      );
      expect(find.text('LOCAL'), findsNothing);
      expect(find.text('晴朗海岸'), findsOneWidget);
      expect(find.text('示例歌手'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
