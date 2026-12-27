// B2 客户端：扫描小票 → 采购流程的桥。
//   * 只把可编辑商品行 + 实付草稿带回；取消/返回不产生任何业务记录；
//   * 已有 run：拍小票预填后仍由用户点「核对并记账」→ 结果页只 commit 一次；
//   * 家庭购物「拍小票」：本地草稿先填写，确认时才 createRun，run_id 一路带到 preview/commit；
//   * 原扫描页「单独记账」：不建 run、不带 run_id，仍由结果页提交一次。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lifeos_app/features/purchase_flow/purchase_flow_page.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_flow_models.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_flow_repository.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_run_capture_view.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_run_share_api.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_run_share_panel.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_scan_draft.dart';
import 'package:lifeos_app/pages/family_hub_page.dart';
import 'package:lifeos_app/pages/universal_scan_page.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';

import 'purchase_flow_test_support.dart';

const _draft = ScanReceiptDraft(
  lines: <ScanReceiptLineDraft>[
    ScanReceiptLineDraft(name: '牛奶', qty: '1', lineTotalCents: 1300),
    ScanReceiptLineDraft(name: '抽纸', qty: '1', lineTotalCents: 600),
  ],
  paidCents: 1900,
  merchant: '好邻居超市',
  occurredAt: '2026-12-26 10:00',
);

const _runPayloadPath = 'purchase-flow/shopping-runs';
const _previewPath = 'purchase-flow/receipts/preview';
const _commitPath = 'purchase-flow/receipts/commit';

String _textOf(WidgetTester tester, Finder field) {
  final editable = find.descendant(
    of: field,
    matching: find.byType(EditableText),
  );
  return tester.widget<EditableText>(editable.first).controller.text;
}

Finder _extraField(String prefix) => find.byWidgetPredicate((w) {
  final k = w.key;
  return k is ValueKey<String> && k.value.startsWith(prefix);
});

class _HubState extends AppState {
  _HubState(String baseUrl) {
    serverUrl = baseUrl;
    apiKey = 'test-key';
    currentMember = <String, dynamic>{
      'id': 'u1',
      'name': '小明',
      'role': 'member',
    };
    familyMembers = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'u1', 'name': '小明'},
      <String, dynamic>{'id': 'u2', 'name': '妈妈'},
    ];
    shopping = <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 's1',
        'title': '牛奶',
        'qty': '2 盒',
        'is_done': 0,
        'claimed_by': null,
        'added_by': '小明',
      },
      <String, dynamic>{
        'id': 's2',
        'title': '鸡蛋',
        'qty': '10 个',
        'is_done': 0,
        'claimed_by': 'id:u1',
        'added_by': '小明',
      },
      <String, dynamic>{
        'id': 's3',
        'title': '别人的清单项',
        'qty': '1 包',
        'is_done': 0,
        'claimed_by': 'id:u2',
        'added_by': '妈妈',
      },
      <String, dynamic>{
        'id': 's4',
        'title': '已经买过',
        'qty': '1 瓶',
        'is_done': 1,
        'claimed_by': null,
        'added_by': '小明',
      },
    ];
  }

  @override
  Future<void> syncAll() async {}

  @override
  Future<void> toggleDoneShopping(Map<String, dynamic> item) async {}

  @override
  Future<void> toggleClaimShopping(Map<String, dynamic> item) async {}

  @override
  Future<void> deleteItem(String path, String id) async {}
}

void main() {
  late FakePurchaseFlowServer server;
  late AppState state;
  HttpOverrides? previousOverrides;

  Future<void> confirmMember(String baseUrl, {AppState? target}) async {
    final memberState = target ?? state;
    final prefs = await SharedPreferences.getInstance();
    final saved = await AccountScope.rememberConfirmed(
      prefs,
      serverUrl: baseUrl,
      memberId: 'u1',
      instanceId: 'inst-a',
    );
    memberState
      ..serverUrl = baseUrl
      ..currentMember = <String, dynamic>{
        'id': 'u1',
        'name': '小明',
        'role': 'member',
      }
      ..accountScopeKey = saved.scopeKey
      ..confirmedIdentity = saved
      ..serverInstance = 'inst-a';
  }

  void useBigSurface(WidgetTester tester) {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(430, 3400);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<void> tapVisible(WidgetTester tester, Finder f) async {
    await tester.ensureVisible(f);
    await tester.pump();
    await tester.tap(f);
    await tester.pump(const Duration(milliseconds: 16));
  }

  /// 让真实的回环 HTTP 与 fake-async 的界面帧交替推进，直到条件成立。
  /// （testWidgets 的 fake async 不会自动等待 socket I/O，必须借 runAsync 让出真实时间。）
  Future<void> waitUntil(
    WidgetTester tester,
    bool Function() condition, {
    String? reason,
    int tries = 200,
  }) async {
    for (var i = 0; i < tries; i++) {
      if (condition()) {
        await tester.pump();
        return;
      }
      // 每轮同时推进 fake 时钟：ApiClient 的瞬时错误重试退避用的是 zone 内 Timer，
      // 只推 16ms 会让退避永远等不到；100ms 兼顾界面帧与重试节奏。
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
    }
    fail('等待条件超时：${reason ?? 'waitUntil'}');
  }

  Future<void> waitFor(
    WidgetTester tester,
    Finder finder, {
    int tries = 200,
  }) async {
    await waitUntil(
      tester,
      () => finder.evaluate().isNotEmpty,
      reason: '$finder',
      tries: tries,
    );
  }

  /// 推进一点真实时间与界面帧（用于 stub 回调、SharedPreferences 等微任务）。
  Future<void> settleIO(WidgetTester tester, {int ms = 60}) async {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(Duration(milliseconds: ms)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }

  /// 真实回环请求在 fake-async 区里会生成 HttpClient 的 15 秒空闲保活计时器；
  /// 测试结束前把时间推过去，避免 postTest 的 `!timersPending` 断言误报。
  Future<void> drainHttpIdleTimers(WidgetTester tester) async {
    await settleIO(tester, ms: 100);
    await tester.pump(const Duration(seconds: 20));
    await tester.pump(const Duration(milliseconds: 400));
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    previousOverrides = openHttpForTest();
    server = await FakePurchaseFlowServer.start();
    state = AppState()
      ..serverUrl = server.baseUrl
      ..apiKey = 'test-key';
    await confirmMember(server.baseUrl);
  });

  tearDown(() async {
    await server.close();
    restoreHttpForTest(previousOverrides);
    state.dispose();
  });

  testWidgets('已有采购：拍小票只预填可编辑行与实付，取消不写任何业务记录', (tester) async {
    useBigSurface(tester);
    final repo = PurchaseFlowRepository(state);
    late final ShoppingRun run;
    await tester.runAsync(() async {
      run = await repo.createRun(title: '周末采购', shoppingItemIds: <String>['s1', 's2']);
    });
    final milkId = run.plannedItems.firstWhere((it) => it.shoppingItemId == 's1').id;
    final eggId = run.plannedItems.firstWhere((it) => it.shoppingItemId == 's2').id;
    var scannerCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PurchaseRunCaptureView(
              state: state,
              run: run,
              openReceiptScanner: (ctx) async {
                scannerCalls++;
                return _draft;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tapVisible(tester, find.byKey(const ValueKey('capture-scan-receipt')));
    await waitUntil(
      tester,
      () => _textOf(tester, find.byKey(const ValueKey('capture-paid'))) == '19.00',
      reason: '扫描草稿预填实付',
    );
    expect(scannerCalls, 1);

    // 计划行命中「牛奶」：实买数量与行金额可编辑；未命中的「抽纸」成为临时加购。
    expect(
      _textOf(tester, find.byKey(ValueKey('direct-qty-$milkId'))),
      '1',
    );
    expect(
      _textOf(tester, find.byKey(ValueKey('direct-price-$milkId'))),
      '13.00',
    );
    expect(
      _textOf(tester, find.byKey(ValueKey('direct-qty-$eggId'))),
      '10',
      reason: '没出现在小票里的计划商品保持原计划数量，不自动清空',
    );
    expect(_textOf(tester, find.byKey(const ValueKey('capture-merchant'))), '好邻居超市');
    expect(_textOf(tester, find.byKey(const ValueKey('capture-paid'))), '19.00');
    expect(
      _extraField('extra-name-'),
      findsOneWidget,
    );
    expect(_textOf(tester, _extraField('extra-name-')), '抽纸');
    expect(_textOf(tester, _extraField('extra-qty-')), '1');
    expect(_textOf(tester, _extraField('extra-price-')), '6.00');

    // 仅预填：预览/提交/建清单都没有发生。
    expect(server.requestsTo('POST', _previewPath), isEmpty);
    expect(server.requestsTo('POST', _commitPath), isEmpty);
    expect(
      server.requestsWhere(
        (r) => r.method == 'POST' && r.path == _runPayloadPath,
      ),
      hasLength(1),
      reason: '只有测试预置 run 时的 createRun',
    );

    // 打开核对弹窗后返回修改：仍然什么都不写。
    await tapVisible(tester, find.byKey(const ValueKey('preview-commit-button')));
    await waitFor(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await tester.tap(find.text('返回修改'));
    await tester.pumpAndSettle();
    expect(server.requestsTo('POST', _previewPath), hasLength(1));
    expect(server.requestsTo('POST', _commitPath), isEmpty);
    expect(
      server.requestsWhere(
        (r) => r.method == 'POST' && r.path == _runPayloadPath,
      ),
      hasLength(1),
    );

    // 再确认一次：preview + commit 都带当前 run_id；commit 只发生一次。
    await tapVisible(tester, find.byKey(const ValueKey('preview-commit-button')));
    await waitFor(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await tapVisible(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await waitUntil(
      tester,
      () => server.requestsTo('POST', _commitPath).isNotEmpty,
      reason: 'commit 发出',
    );
    await settleIO(tester, ms: 100);

    final previews = server.requestsTo('POST', _previewPath);
    final commits = server.requestsTo('POST', _commitPath);
    expect(previews, hasLength(2));
    expect(previews.last.body['run_id'], run.runId);
    expect(commits, hasLength(1));
    expect(commits.single.body['run_id'], run.runId);
    final sentItems = commits.single.body['items'] as List<dynamic>;
    expect(sentItems, hasLength(3), reason: '牛奶 + 鸡蛋 + 抽纸 = 3 行');
    final milk = sentItems.cast<Map<String, dynamic>>().firstWhere(
      (i) => i['name'] == '牛奶',
    );
    expect(milk['shopping_item_id'], 's1');
    expect(milk['qty'], '1');
    expect(milk['line_total_cents'], 1300);
    final tissue = sentItems.cast<Map<String, dynamic>>().firstWhere(
      (i) => i['name'] == '抽纸',
    );
    expect(tissue['shopping_item_id'], isNull);
    expect(tissue['substitute_for_shopping_item_id'], isNull);
    expect(tissue['save_pantry'], isFalse);
    await drainHttpIdleTimers(tester);
  });

  testWidgets('已有采购：扫描取消（返回 null）或扫描失败仍可手填并提交', (tester) async {
    useBigSurface(tester);
    final repo = PurchaseFlowRepository(state);
    late final ShoppingRun run;
    await tester.runAsync(() async {
      run = await repo.createRun(title: '周末采购', shoppingItemIds: <String>['s1']);
    });
    var mode = 0; // 0 null, 1 throw
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PurchaseRunCaptureView(
              state: state,
              run: run,
              openReceiptScanner: (ctx) async {
                if (mode == 1) throw StateError('识别服务不可用');
                return null;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 首次取消 → 原计划数量保留，实付为空，也没有错误。
    await tapVisible(tester, find.byKey(const ValueKey('capture-scan-receipt')));
    await settleIO(tester);
    final milkId = run.plannedItems.first.id;
    expect(_textOf(tester, find.byKey(ValueKey('direct-qty-$milkId'))), '2');
    expect(_textOf(tester, find.byKey(const ValueKey('capture-paid'))), '');
    expect(find.byKey(const ValueKey('capture-error-banner')), findsNothing);

    // 识别异常 → 明确报错但不阻塞手填。
    mode = 1;
    await tapVisible(tester, find.byKey(const ValueKey('capture-scan-receipt')));
    await waitFor(tester, find.byKey(const ValueKey('capture-error-banner')));
    expect(find.textContaining('识别服务不可用'), findsOneWidget);

    // 手填实付并提交：无图也能完成。
    await tester.enterText(find.byKey(const ValueKey('capture-paid')), '15.50');
    await tester.pump();
    await tapVisible(tester, find.byKey(const ValueKey('preview-commit-button')));
    await waitFor(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await tapVisible(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await waitUntil(
      tester,
      () => server.requestsTo('POST', _commitPath).isNotEmpty,
      reason: '手填 commit 发出',
    );
    await settleIO(tester, ms: 100);
    final commits = server.requestsTo('POST', _commitPath);
    expect(commits, hasLength(1));
    expect(commits.single.body['run_id'], run.runId);
    expect(commits.single.body['paid_cents'], 1550);
    await drainHttpIdleTimers(tester);
  });

  testWidgets('家庭购物拍小票：本地草稿自动打开扫描页，返回后可手填；确认才建 run 并只提交一次', (tester) async {
    useBigSurface(tester);
    final hubState = _HubState(server.baseUrl);
    addTearDown(hubState.dispose);
    // 家庭页用的是独立的 _HubState；真实应用里它同样带着已确认的账号分区。
    // 未确认身份时采购仓库会拒绝保存待确认提交（因此也不会发起 commit）。
    await confirmMember(server.baseUrl, target: hubState);
    await tester.pumpWidget(MaterialApp(home: FamilyHubPage(state: hubState)));
    await tester.pump();

    // 默认勾选待认领/我认领的未买项：s1 牛奶、s2 鸡蛋；不含别人认领的 s3 和已买的 s4。
    expect(find.text('拍小票（已选 2）'), findsOneWidget);
    expect(find.byKey(const ValueKey('family-hub-scan-receipt')), findsOneWidget);

    // 只取消 s2：仍会带着 s1 进采购草稿。
    await tapVisible(tester, find.byKey(const ValueKey('family-hub-pick-s2')));
    expect(find.text('拍小票（已选 1）'), findsOneWidget);
    // 再勾回来。
    await tapVisible(tester, find.byKey(const ValueKey('family-hub-pick-s2')));
    expect(find.text('拍小票（已选 2）'), findsOneWidget);

    final postsBefore = server.requestsWhere((r) => r.method == 'POST').length;
    await tapVisible(tester, find.byKey(const ValueKey('family-hub-scan-receipt')));
    // 进入本地草稿填写区后首帧自动打开扫描页；此时没有任何写请求。
    await waitFor(tester, find.byType(UniversalScanPage));
    expect(
      tester.widget<UniversalScanPage>(find.byType(UniversalScanPage))
          .returnToPurchaseLabel,
      '带回采购清单',
    );
    expect(
      server.requestsWhere((r) => r.method == 'POST').length,
      postsBefore,
      reason: '打开扫描页不应 createRun/preview/commit',
    );

    // 不选图直接返回：回到可手填的采购草稿，仍然没有写请求。
    // 采购页仍在栈底，页面切换动画中可能同时存在两个 Back 按钮；直接用导航栈 pop。
    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await tester.pump();
    await waitUntil(
      tester,
      () =>
          find.byType(UniversalScanPage).evaluate().isEmpty &&
          find.byType(PurchaseRunCaptureView).evaluate().isNotEmpty,
      reason: '返回采购草稿',
    );
    expect(find.byKey(const ValueKey('direct-qty-draft-s1')), findsOneWidget);
    expect(find.byKey(const ValueKey('direct-qty-draft-s2')), findsOneWidget);
    expect(
      server.requestsWhere((r) => r.method == 'POST').length,
      postsBefore,
    );

    // 手填实付，打开核对弹窗后取消：不建 run、不提交。
    await tester.enterText(find.byKey(const ValueKey('capture-paid')), '38.60');
    await tester.pump();
    await tapVisible(tester, find.byKey(const ValueKey('preview-commit-button')));
    await waitFor(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await tester.tap(find.text('返回修改'));
    await tester.pumpAndSettle();
    // 打开核对弹窗前只做一次不落库的只读预览（save_draft=false），
    // 预览不是业务记录；此时既没有 createRun，也没有 commit。
    final previewsAfterCancel = server.requestsTo('POST', _previewPath);
    expect(previewsAfterCancel, hasLength(1));
    expect(previewsAfterCancel.single.body['save_draft'], isFalse);
    expect(previewsAfterCancel.single.body['run_id'], isNull);
    expect(server.requestsTo('POST', _commitPath), isEmpty);
    expect(
      server.requestsWhere(
        (r) => r.method == 'POST' && r.path == _runPayloadPath,
      ),
      isEmpty,
      reason: '取消后不应有 createRun',
    );

    // 确认：先 createRun（仅一次），随后 preview/commit 的 run_id 都是新 run。
    await tapVisible(tester, find.byKey(const ValueKey('preview-commit-button')));
    await waitFor(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await tapVisible(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await waitUntil(
      tester,
      () => server.requestsTo('POST', _commitPath).isNotEmpty,
      reason:
          '草稿 run 的 commit 发出；已发生请求：'
          '${server.requests.map((r) => '${r.method} ${r.path}').join(' | ')}'
          '；界面提示：'
          '${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data ?? '').where((s) => s.contains('失败') || s.contains('不能') || s.contains('没有保存') || s.contains('金额') || s.contains('至少') || s.contains('请') || s.contains('清单')).join(' / ')}',
    );
    await settleIO(tester, ms: 100);

    final creates = server.requestsWhere(
      (r) => r.method == 'POST' && r.path == _runPayloadPath,
    );
    expect(creates, hasLength(1));
    final createBody = creates.single.body;
    // 与服务端/仓库契约一致：items = [{shopping_item_id: ...}, ...]。
    final rawItems = createBody['items'];
    expect(rawItems, isA<List<dynamic>>());
    final ids = <String>[
      for (final raw in rawItems as List<dynamic>)
        ((raw as Map<String, dynamic>)['shopping_item_id'] ?? '').toString(),
    ];
    expect(ids, <String>['s1', 's2']);
    final newRunId = server.runs.keys.last;
    final previews = server.requestsTo('POST', _previewPath);
    final commits = server.requestsTo('POST', _commitPath);
    expect(previews, hasLength(2), reason: '取消一次 + 确认一次，均为只读预览');
    expect(previews.every((r) => r.body['save_draft'] == false), isTrue);
    expect(previews.last.body['run_id'], isNull, reason: '确认前还没有 run，预览不带 run_id');
    expect(commits, hasLength(1));
    expect(commits.single.body['run_id'], newRunId);
    expect(commits.single.body['paid_cents'], 3860);
    await drainHttpIdleTimers(tester);
  });

  testWidgets('原扫描页单独记账：不带 run_id、不建清单，只由结果页提交一次', (tester) async {
    useBigSurface(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: PurchaseFlowPage(
          state: state,
          title: '单独记账',
          initialScanDraft: _draft,
          standaloneDraft: true,
        ),
      ),
    );
    await tester.pump();
    await waitFor(tester, find.byType(PurchaseRunCaptureView));
    // 单独记账没有计划清单：小票里的两行都成为可编辑的临时加购。
    final extraNames = tester
        .widgetList<TextFormField>(_extraField('extra-name-'))
        .map((f) => f.controller?.text)
        .toList();
    expect(extraNames, <String>['牛奶', '抽纸']);
    expect(_textOf(tester, find.byKey(const ValueKey('capture-paid'))), '19.00');
    // 单独记账没有采购清单：不显示「只更新清单」。
    expect(find.byKey(const ValueKey('match-only-button')), findsNothing);

    await tapVisible(tester, find.byKey(const ValueKey('preview-commit-button')));
    await waitFor(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await tapVisible(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await waitUntil(
      tester,
      () => server.requestsTo('POST', _commitPath).isNotEmpty,
      reason: '单独记账 commit 发出',
    );
    await settleIO(tester, ms: 100);

    expect(
      server.requestsWhere(
        (r) => r.method == 'POST' && r.path == _runPayloadPath,
      ),
      isEmpty,
    );
    final previews = server.requestsTo('POST', _previewPath);
    final commits = server.requestsTo('POST', _commitPath);
    expect(previews, hasLength(1));
    expect(previews.single.body['run_id'], isNull);
    expect(commits, hasLength(1));
    expect(commits.single.body['run_id'], isNull);
    expect(commits.single.body['paid_cents'], 1900);
    final items = (commits.single.body['items'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    expect(items.map((i) => i['name']), containsAll(<String>['牛奶', '抽纸']));
    for (final it in items) {
      expect(it['shopping_item_id'], isNull);
      expect(it['substitute_for_shopping_item_id'], isNull);
      expect(it['save_pantry'], isFalse);
      expect(it['record_price'], isTrue);
    }
    await drainHttpIdleTimers(tester);
  });

  testWidgets('原扫描页带入已有采购：preview/commit 带同一 run_id，不新建清单', (tester) async {
    useBigSurface(tester);
    final repo = PurchaseFlowRepository(state);
    late final ShoppingRun run;
    await tester.runAsync(() async {
      run = await repo.createRun(title: '已有采购', shoppingItemIds: <String>['s1', 's2']);
    });
    final milkId = run.plannedItems.firstWhere((it) => it.shoppingItemId == 's1').id;
    await tester.pumpWidget(
      MaterialApp(
        home: PurchaseFlowPage(
          state: state,
          initialRunId: run.runId,
          initialScanDraft: _draft,
        ),
      ),
    );
    await tester.pump();
    await waitFor(tester, find.byType(PurchaseRunCaptureView));
    await waitUntil(
      tester,
      () => _textOf(tester, find.byKey(const ValueKey('capture-paid'))) == '19.00',
      reason: '已有 run 预填扫描草稿',
    );
    expect(find.byKey(ValueKey('direct-qty-$milkId')), findsOneWidget);
    expect(
      server.requestsWhere(
        (r) => r.method == 'POST' && r.path == _runPayloadPath,
      ),
      hasLength(1),
      reason: '只有测试预置 run 的那一次',
    );

    await tapVisible(tester, find.byKey(const ValueKey('preview-commit-button')));
    await waitFor(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await tapVisible(tester, find.byKey(const ValueKey('confirm-commit-button')));
    await waitUntil(
      tester,
      () => server.requestsTo('POST', _commitPath).isNotEmpty,
      reason: '已有 run 的 commit 发出',
    );
    await settleIO(tester, ms: 100);
    final commits = server.requestsTo('POST', _commitPath);
    expect(commits, hasLength(1));
    expect(commits.single.body['run_id'], run.runId);
    expect(server.requestsTo('POST', _previewPath).single.body['run_id'], run.runId);
    await drainHttpIdleTimers(tester);
  });

  group('ScanReceiptDraft 轻量草稿桥', () {
    test('只校验行名/数量与实付，不强制行合计等于实付（整单优惠在核对页校验）', () {
      const draft = ScanReceiptDraft(
        lines: <ScanReceiptLineDraft>[
          ScanReceiptLineDraft(name: '牛奶', qty: '2', lineTotalCents: 3000),
        ],
        paidCents: 2500,
      );
      expect(draft.validateForPurchase(), isEmpty);

      const bad = ScanReceiptDraft(
        lines: <ScanReceiptLineDraft>[
          ScanReceiptLineDraft(name: ' ', qty: '', lineTotalCents: null),
        ],
        paidCents: 0,
      );
      final issues = bad.validateForPurchase();
      expect(issues, contains('第 1 行商品名称为空'));
      expect(issues, contains('第 1 行数量为空'));
      expect(issues, contains('实付金额必须大于 0'));
      expect(const ScanReceiptDraft(lines: <ScanReceiptLineDraft>[], paidCents: 1).validateForPurchase(), contains('至少需要一条商品行'));
    });

    test('不搬运副作用字段：购物项/支付/库存/价格记录都由采购页显式决定', () {
      const draft = ScanReceiptDraft(
        lines: <ScanReceiptLineDraft>[
          ScanReceiptLineDraft(name: ' 牛奶 ', qty: ' 2 ', lineTotalCents: 1300, unit: '盒'),
          ScanReceiptLineDraft(name: '抽纸', qty: '1', lineTotalCents: null),
        ],
        paidCents: 1300,
        merchant: ' 好邻居 ',
        occurredAt: '2026-12-26 10:00',
      );
      final payload = draft.toReceiptPayloadDraft(
        receiptId: 'r-1',
        occurredAtIso: '2026-12-26T10:00:00.000',
        runId: 'run-1',
        shoppingItemIdByLineName: <String, String>{'牛奶': 's1'},
      );
      expect(payload.runId, 'run-1');
      expect(payload.merchant, '好邻居');
      expect(payload.paidCents, 1300);
      expect(payload.subtotalCents, isNull);
      expect(payload.items, hasLength(2));
      final milk = payload.items[0];
      expect(milk.name, '牛奶');
      expect(milk.qty, '2');
      expect(milk.unit, '盒');
      expect(milk.lineTotalCents, 1300);
      expect(milk.shoppingItemId, 's1');
      expect(milk.substituteForShoppingItemId, isNull);
      expect(milk.isFood, isFalse);
      expect(milk.savePantry, isFalse);
      expect(milk.recordPrice, isTrue);
      final tissue = payload.items[1];
      expect(tissue.recordPrice, isFalse, reason: '没有金额的行不应记价格');
      expect(tissue.savePantry, isFalse);
      final json = payload.toJson();
      expect(json['run_id'], 'run-1');
      expect(json['matched_payment_event_id'], isNull);
      expect(json['receipt_url'], isNull);
    });
  });

  group('采购清单共享授权（owner 显式操作）', () {
    test('API 对齐：只读 list，显式 family/member 授权，按 share_id / all 撤销', () async {
      final repo = PurchaseFlowRepository(state);
      final run = await repo.createRun(
        title: '共享测试',
        shoppingItemIds: <String>['s1'],
      );
      final api = PurchaseRunShareApi(state);
      final sharesPath = 'purchase-flow/shopping-runs/${run.runId}/shares';

      // 初次只读，不产生任何授权。
      var result = await api.listShares(run.runId);
      expect(result.shares, isEmpty);
      expect(
        server.requestsWhere(
          (r) => r.method == 'POST' && r.path == sharesPath,
        ),
        isEmpty,
      );
      expect(server.requestsTo('GET', sharesPath), hasLength(1));

      // 显式共享给家人。
      result = await api.shareWithFamily(run.runId);
      expect(result.shares, hasLength(1));
      expect(result.shares.single.isFamily, isTrue);
      expect(result.shares.single.active, isTrue);
      expect(server.requestsTo('POST', sharesPath).single.body['scope'], 'family');

      // 显式指定两位成员：逐个 scope=member + viewer_id，不伪造 member_ids。
      result = await api.shareWithMembers(run.runId, <String>['u2', 'u3']);
      expect(result.activeShares, hasLength(3));
      final posts = server.requestsTo('POST', sharesPath);
      expect(posts, hasLength(3));
      expect(posts[1].body['scope'], 'member');
      expect(posts[1].body['viewer_id'], 'u2');
      expect(posts[2].body['viewer_id'], 'u3');

      // 按 share_id 精确撤销 u2。
      final u2 = result.activeShares.firstWhere((s) => s.viewerId == 'u2');
      final revoked = await api.revokeShares(run.runId, shareId: u2.shareId);
      expect(revoked.revokedCount, 1);
      expect(revoked.activeShares.any((s) => s.viewerId == 'u2'), isFalse);
      expect(
        server.requestsTo('POST', '$sharesPath/revoke').single.body,
        <String, dynamic>{'share_id': u2.shareId},
      );

      // 撤销全部：all=true。
      final cleared = await api.revokeShares(run.runId, all: true);
      expect(cleared.activeShares, isEmpty);
      expect(
        server.requestsTo('POST', '$sharesPath/revoke').last.body['all'],
        true,
      );
    });

    testWidgets('共享面板：初始只读不自动授权；只有点按钮才共享/指定成员/撤销', (tester) async {
      state.familyMembers = <Map<String, dynamic>>[
        <String, dynamic>{'id': 'u1', 'name': '小明'},
        <String, dynamic>{'id': 'u2', 'name': '妈妈'},
        <String, dynamic>{'id': 'u3', 'name': '爸爸'},
      ];
      final repo = PurchaseFlowRepository(state);
      late final ShoppingRun run;
      await tester.runAsync(() async {
        run = await repo.createRun(
          title: '共享面板',
          shoppingItemIds: <String>['s1'],
        );
      });
      final sharesPath = 'purchase-flow/shopping-runs/${run.runId}/shares';
      final revokePath = '$sharesPath/revoke';

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PurchaseRunSharePanel(state: state, runId: run.runId),
            ),
          ),
        ),
      );
      await tester.pump();
      await waitFor(tester, find.text('尚未共享给其他成员'));

      // 初始只读一次：不自动授予任何共享。
      expect(find.text('尚未共享给其他成员'), findsOneWidget);
      expect(server.requestsTo('GET', sharesPath), hasLength(1));
      expect(server.requestsTo('POST', sharesPath), isEmpty);
      expect(server.requestsTo('POST', revokePath), isEmpty);

      // 1) 显式「共享给家人」。
      await tapVisible(tester, find.byKey(const ValueKey('share-with-family')));
      await waitUntil(
        tester,
        () => find.text('已共享：家人可见').evaluate().isNotEmpty,
        reason: '共享给家人后的状态文案',
      );
      expect(server.requestsTo('POST', sharesPath), hasLength(1));
      expect(server.requestsTo('POST', sharesPath).single.body['scope'], 'family');
      expect(find.text('已共享：家人可见'), findsOneWidget);
      expect(find.byKey(const ValueKey('revoke-all-shares')), findsOneWidget);

      // 2) 显式「指定成员」：弹窗只列其他成员，勾选并确认后才授权。
      await tapVisible(tester, find.byKey(const ValueKey('share-with-member')));
      await waitFor(tester, find.byKey(const ValueKey('share-member-u2')));
      expect(find.byKey(const ValueKey('share-member-u1')), findsNothing);
      expect(find.byKey(const ValueKey('share-member-u3')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('share-member-u2')));
      await tester.pump();
      await tapVisible(tester, find.byKey(const ValueKey('share-members-confirm')));
      await waitUntil(
        tester,
        () => find.textContaining('指定成员：妈妈').evaluate().isNotEmpty,
        reason: '指定成员后的状态文案',
      );
      expect(server.requestsTo('POST', sharesPath), hasLength(2));
      expect(
        server.requestsTo('POST', sharesPath).last.body,
        <String, dynamic>{'scope': 'member', 'viewer_id': 'u2'},
      );

      // 3) 撤销单个成员的共享。
      final u2 = server.runShares[run.runId]!.firstWhere(
        (s) => s['viewer_id'] == 'u2',
      );
      await tapVisible(
        tester,
        find.byKey(ValueKey<String>('revoke-share-${u2['share_id']}')),
      );
      await waitUntil(
        tester,
        () => find.textContaining('指定成员：妈妈').evaluate().isEmpty,
        reason: '撤销指定成员后的状态',
      );
      expect(
        server.requestsTo('POST', revokePath).single.body,
        <String, dynamic>{'share_id': u2['share_id']},
      );
      expect(find.textContaining('指定成员：妈妈'), findsNothing);
      expect(find.text('已共享：家人可见'), findsOneWidget);

      // 4) 撤销全部共享。
      await tapVisible(tester, find.byKey(const ValueKey('revoke-all-shares')));
      await waitFor(tester, find.text('尚未共享给其他成员'));
      expect(
        server.requestsTo('POST', revokePath).last.body['all'],
        true,
      );
      expect(find.text('尚未共享给其他成员'), findsOneWidget);
      expect(find.text('已共享：家人可见'), findsNothing);
      await drainHttpIdleTimers(tester);
    });
  });
}
