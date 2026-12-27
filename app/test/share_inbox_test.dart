import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/outbox.dart';
import 'package:lifeos_app/services/shared_text_inbox_watcher.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 1.5.2 分享扩展（ACTION_SEND → 收集箱）客户端回归。
///
/// - 原生侧（MainActivity）负责接收 ACTION_SEND text/plain 并暂存 EXTRA_TEXT，
///   Dart 通过 MethodChannel('com.lifeos/native').consumeSharedText 读取一次即清空。
/// - 客户端把文本写入 `inbox`（source=share，kind=link/text），走乐观更新 + outbox。
/// - 冷启动（initState 后）与热启动（singleTop → onNewIntent → resumed）都要消费。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.lifeos/native');
  String? sharedText;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sharedText = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'consumeSharedText') {
            final t = sharedText;
            sharedText = null; // 与 MainActivity 一致：consume 后清空，不重复消费
            return t;
          }
          return null;
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  /// 已配置（有 serverUrl/apiKey，会入 outbox 并尝试后台发送）但服务端不可达：
  /// 写路径的本地乐观更新与 outbox 入队仍可断言（与 acc_data_151_test 的本地断言方式一致）。
  /// F2：分享只允许在身份确认且分区/outbox 绑定一致后消费，这里补齐已确认身份与 scoped outbox。
  Future<AppState> newState() async {
    const baseUrl = 'http://127.0.0.1:1';
    const instanceId = 'inst-test';
    const memberId = 'u-test';
    final s = AppState()
      ..serverUrl = baseUrl
      ..apiKey = 'fake-test-key'
      ..serverInstance = instanceId;
    addTearDown(s.dispose);
    final scopeKey = '${AccountScope.normalizeServerUrl(baseUrl)}|$instanceId|$memberId';
    s
      ..accountScopeKey = scopeKey
      ..confirmedIdentity = const ConfirmedIdentity(
        baseUrl: baseUrl,
        memberId: memberId,
        instanceId: instanceId,
      )
      ..initLocalReady = true;
    final prefs = await SharedPreferences.getInstance();
    s.outbox.attach(
      prefs,
      storageKey: AccountScope.scopedKey(
        kOutboxPrefsKey,
        AccountScope.scopeIdOf(scopeKey),
      ),
    );
    return s;
  }

  test('分享链接存入收集箱：去空白、source=share、kind=link，并进入 outbox 发送', () async {
    sharedText = '  https://example.com/a?b=1  ';
    final s = await newState();
    final text = await s.consumeSharedTextToInbox();
    expect(text, 'https://example.com/a?b=1');
    expect(s.inbox, hasLength(1));
    final item = s.inbox.first;
    expect(item['content'], 'https://example.com/a?b=1');
    expect(item['source'], 'share');
    expect(item['kind'], 'link');
    // 进入 outbox：后台 flush 会把 inbox upsert 发往服务端
    final entry = s.outbox.entries.single;
    expect(entry.op, 'upsert');
    expect(entry.resource, 'inbox');
    expect(entry.payload['content'], 'https://example.com/a?b=1');
    expect(entry.payload['source'], 'share');
    expect(entry.payload['kind'], 'link');
    // 再次消费：原生侧已清空 → null，不重复入库
    expect(await s.consumeSharedTextToInbox(), isNull);
    expect(s.inbox, hasLength(1));
    await _settleOutbox(s);
  });

  test('新路径返回已保存条目 id，监听器把 id 交给提示条', () async {
    sharedText = '下次带伞';
    final s = await newState();
    final saved = await s.consumeSharedTextToInboxWithId();
    expect(saved, isNotNull);
    expect(saved!.text, '下次带伞');
    expect(saved.id, s.inbox.single['id']);
    expect(await s.consumeSharedTextToInboxWithId(), isNull);

    final watcher = SharedTextInboxWatcher(
      consumeWithId: () async => (id: 'inbox-1', text: '带回执'),
      onSavedWithId: (id, text) {
        expect(id, 'inbox-1');
        expect(text, '带回执');
      },
    );
    await watcher.consumeNow();
    await _settleOutbox(s);
  });

  test('纯文本分享 kind=text；空白分享忽略', () async {
    sharedText = '周末去青城山';
    final s = await newState();
    expect(await s.consumeSharedTextToInbox(), '周末去青城山');
    expect(s.inbox.single['kind'], 'text');
    expect(s.inbox.single['source'], 'share');
    sharedText = '   ';
    expect(await s.consumeSharedTextToInbox(), isNull);
    expect(s.inbox, hasLength(1));
    await _settleOutbox(s);
  });

  test('未配置服务器时不消费原生分享（文本保留，配置后再处理）', () async {
    sharedText = 'https://example.com';
    final s = AppState()
      ..serverUrl = ''
      ..apiKey = '';
    addTearDown(s.dispose);
    expect(await s.consumeSharedTextToInbox(), isNull);
    expect(s.inbox, isEmpty);
    expect(sharedText, 'https://example.com');
  });

  testWidgets('回到前台（resumed）时消费分享：热启动 singleTop 不丢文本', (tester) async {
    final saved = <String>[];
    var calls = 0;
    final watcher = SharedTextInboxWatcher(
      consume: () async {
        calls++;
        final t = sharedText;
        sharedText = null;
        return t;
      },
      onSaved: saved.add,
    )..attach();
    addTearDown(watcher.detach);

    // 非 resumed 状态不消费
    sharedText = '第一条';
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(calls, 0);
    expect(saved, isEmpty);

    // App 在后台 → 分享进来 → onNewIntent 后回到前台 resumed → 消费
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(saved, ['第一条']);
    expect(calls, 1);

    // 没有新的分享时 resumed 不产生提示
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(saved, ['第一条']);
    expect(calls, 2);

    // 切后台再分享一条，回到前台再消费
    sharedText = '第二条';
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(saved, ['第一条', '第二条']);
    expect(calls, 3);
  });

  testWidgets('consume 抛异常不未捕获、不阻断后续消费', (tester) async {
    var n = 0;
    final saved = <String>[];
    final watcher = SharedTextInboxWatcher(
      consume: () async {
        n++;
        if (n == 1) throw StateError('channel unavailable');
        return 'ok';
      },
      onSaved: saved.add,
    )..attach();
    addTearDown(watcher.detach);

    await watcher.consumeNow();
    expect(saved, isEmpty);
    await watcher.consumeNow();
    expect(saved, ['ok']);
  });

  testWidgets('冷启动提示：首次消费早于 Scaffold 挂载，帧结束后仍弹出「已存入收集箱」', (tester) async {
    final scaffoldKey = GlobalKey<ScaffoldState>();
    await tester.pumpWidget(
      MaterialApp(home: _HintBeforeScaffoldMount(scaffoldKey: scaffoldKey)),
    );
    await tester.pump();
    expect(find.text('已存入收集箱'), findsOneWidget);
  });

  testWidgets('分享入箱提示提供「查看」动作并只回调一次', (tester) async {
    final scaffoldKey = GlobalKey<ScaffoldState>();
    var opened = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: _HintBeforeScaffoldMount(
          scaffoldKey: scaffoldKey,
          onOpen: () => opened++,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 750));
    expect(find.text('查看'), findsOneWidget);
    await tester.tap(find.text('查看'));
    await tester.pump();
    expect(opened, 1);
  });
}

/// 等待成功入箱后的后台补发尝试结束（测试服务器不可达，条目仍留在队列里），
/// 避免测试结束时后台 Future 仍在访问已 dispose 的 AppState。
Future<void> _settleOutbox(AppState s) async {
  await Future<void>.delayed(const Duration(milliseconds: 20));
  final sw = Stopwatch()..start();
  while (s.outbox.isFlushing) {
    if (sw.elapsed > const Duration(seconds: 10)) {
      fail('outbox flush settle timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  await Future<void>.delayed(const Duration(milliseconds: 20));
}

/// 模拟冷启动：在 Scaffold 尚未挂载的 initState 里请求「已存入收集箱」提示。
class _HintBeforeScaffoldMount extends StatefulWidget {
  const _HintBeforeScaffoldMount({
    required this.scaffoldKey,
    this.onOpen,
  });

  final GlobalKey<ScaffoldState> scaffoldKey;
  final VoidCallback? onOpen;

  @override
  State<_HintBeforeScaffoldMount> createState() =>
      _HintBeforeScaffoldMountState();
}

class _HintBeforeScaffoldMountState extends State<_HintBeforeScaffoldMount> {
  @override
  void initState() {
    super.initState();
    expect(widget.scaffoldKey.currentContext, isNull);
    showSharedSavedHintAfterFrame(widget.scaffoldKey, onOpen: widget.onOpen);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(key: widget.scaffoldKey, body: const SizedBox.shrink());
  }
}
