import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/outbox.dart';
import 'package:lifeos_app/services/shared_text_inbox_watcher.dart';
// 测试需要子类化 InMemorySharedPreferencesStore 来注入写盘失败；该包是
// shared_preferences 的传递依赖，生产代码不直接依赖它。
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// F2「分享到收集箱」身份确认窗口 + 两阶段持久草稿回归。
///
/// 新原生协议：`peekSharedText`（只读最旧草稿）→ 入箱成功 →
/// `ackSharedText(id)`（按 id 删除）；`consumeSharedText` 保留为旧通道兼容。
/// 旧测试桩 / 旧原生只实现 `consumeSharedText` 时，AppState 自动回退到破坏性消费。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.lifeos/native');
  const baseUrl = 'http://127.0.0.1:1';
  const instanceId = 'inst-a';

  late _FakeNativeShareStore native;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    native = _FakeNativeShareStore();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          return native.handle(call);
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    // 恢复默认内存 store，避免某个用例的注入 store 泄漏到后续文件/用例。
    SharedPreferences.setMockInitialValues({});
  });

  String scopeOf(String memberId) => '$baseUrl|$instanceId|$memberId';

  ConfirmedIdentity identityOf(String memberId) => ConfirmedIdentity(
    baseUrl: baseUrl,
    memberId: memberId,
    instanceId: instanceId,
  );

  /// 模拟「身份已确认、分区与 outbox 已绑定」的稳定状态。
  Future<AppState> readyState({String memberId = 'u1'}) async {
    final scope = scopeOf(memberId);
    final s = AppState()
      ..serverUrl = baseUrl
      ..apiKey = 'key-$memberId'
      ..serverInstance = instanceId
      ..accountScopeKey = scope
      ..confirmedIdentity = identityOf(memberId)
      ..initLocalReady = true;
    addTearDown(s.dispose);
    final prefs = await SharedPreferences.getInstance();
    s.outbox.attach(
      prefs,
      storageKey: AccountScope.scopedKey(
        kOutboxPrefsKey,
        AccountScope.scopeIdOf(scope),
      ),
    );
    return s;
  }

  test('未确认身份（含冷启动 initLocalReady）不消费也绝不 peek，原生草稿保留', () async {
    final s = AppState()
      ..serverUrl = baseUrl
      ..apiKey = 'key-a'
      ..initLocalReady = true;
    addTearDown(s.dispose);
    s.outbox.bindEmpty();
    native.push('未确认时的分享');

    expect(s.initLocalReady, isTrue);
    expect(s.confirmedIdentity, isNull);
    expect(s.canConsumeSharedText, isFalse);
    expect(s.shareReadyScopeKey, isNull);
    expect(await s.consumeSharedTextToInboxWithId(), isNull);
    // 旧兼容入口同样被身份门槛挡住，不返回、不消费。
    expect(await s.consumeSharedTextToInbox(), isNull);

    expect(s.inbox, isEmpty);
    expect(s.outbox.entries, isEmpty);
    expect(native.drafts, hasLength(1));
    expect(native.calls, isEmpty, reason: '未确认时连 peek 都不应发生');
  });

  test('身份/分区/outbox 绑定任一不一致都不消费；全部就绪才允许 peek', () async {
    final prefs = await SharedPreferences.getInstance();
    final scopeA = scopeOf('u1');
    final scopeB = scopeOf('u2');
    final s = AppState()
      ..serverUrl = baseUrl
      ..apiKey = 'key-a'
      ..serverInstance = instanceId
      ..confirmedIdentity = identityOf('u1')
      ..accountScopeKey = scopeB; // 已确认 A，但当前读取分区还是 B
    addTearDown(s.dispose);
    native.push('不能误归账号');
    expect(s.canConsumeSharedText, isFalse);
    expect(await s.consumeSharedTextToInboxWithId(), isNull);
    expect(native.calls, isEmpty);
    expect(native.drafts, hasLength(1));

    // 分区改回 A，但 outbox 还没绑定
    s.accountScopeKey = scopeA;
    expect(s.canConsumeSharedText, isFalse);

    // outbox 绑在别的分区
    s.outbox.attach(
      prefs,
      storageKey: AccountScope.scopedKey(
        kOutboxPrefsKey,
        AccountScope.scopeIdOf(scopeB),
      ),
    );
    expect(s.canConsumeSharedText, isFalse);
    expect(await s.consumeSharedTextToInboxWithId(), isNull);
    expect(native.calls, isEmpty);

    // outbox 被置空（saveConnection 的确认窗口）
    s.outbox.attach(
      prefs,
      storageKey: AccountScope.scopedKey(
        kOutboxPrefsKey,
        AccountScope.scopeIdOf(scopeA),
      ),
    );
    s.outbox.bindEmpty();
    expect(s.canConsumeSharedText, isFalse);

    // 重新绑定到 A 的 scoped key：此时才就绪
    s.outbox.attach(
      prefs,
      storageKey: AccountScope.scopedKey(
        kOutboxPrefsKey,
        AccountScope.scopeIdOf(scopeA),
      ),
    );
    expect(s.canConsumeSharedText, isTrue);
    expect(s.shareReadyScopeKey, scopeA);
    expect(native.calls, isEmpty);

    // 配置不完整也不就绪
    s.apiKey = '';
    expect(s.canConsumeSharedText, isFalse);
    expect(await s.consumeSharedTextToInboxWithId(), isNull);
    expect(native.calls, isEmpty);

    s.apiKey = 'key-a';
    final saved = await s.consumeSharedTextToInboxWithId();
    expect(saved?.text, '不能误归账号');
    expect(s.inbox.single['id'], saved!.id);
    await _settle(s);
  });

  test('身份从 null→已确认后 watcher 自动补消费一次，只生成一条 inbox/outbox 记录', () async {
    final s = AppState()
      ..serverUrl = baseUrl
      ..apiKey = 'key-b'
      ..initLocalReady = true;
    addTearDown(s.dispose);
    s.outbox.bindEmpty();
    final ready = _ManualReadiness();
    addTearDown(ready.dispose);
    final saved = <({String id, String text})>[];
    final watcher = SharedTextInboxWatcher(
      consumeWithId: () => s.consumeSharedTextToInboxWithId(),
      onSavedWithId: (id, text) => saved.add((id: id, text: text)),
      readyKey: () => s.shareReadyScopeKey,
      readiness: ready,
    )..attach();
    addTearDown(watcher.detach);
    native.push('确认后才入箱');

    // 冷启动：initLocalReady=true 但身份未确认。挂载/通知/显式 consumeNow 都不消费。
    ready.ping();
    await watcher.consumeNow();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(saved, isEmpty);
    expect(s.inbox, isEmpty);
    expect(s.outbox.entries, isEmpty);
    expect(native.drafts, hasLength(1));
    expect(native.calls, isEmpty);

    // /api/me 确认 B：按真实代码顺序设置身份/分区/outbox 绑定，然后 notifyListeners。
    final prefs = await SharedPreferences.getInstance();
    final scopeB = scopeOf('u2');
    s
      ..serverInstance = instanceId
      ..accountScopeKey = scopeB
      ..confirmedIdentity = identityOf('u2');
    s.outbox.attach(
      prefs,
      storageKey: AccountScope.scopedKey(
        kOutboxPrefsKey,
        AccountScope.scopeIdOf(scopeB),
      ),
    );
    expect(s.canConsumeSharedText, isTrue);
    expect(s.shareReadyScopeKey, scopeB);
    ready.ping();

    await _waitFor(
      () => saved.length == 1 && s.inbox.length == 1 && native.drafts.isEmpty,
      reason: '确认后自动补消费',
    );
    expect(saved.single.text, '确认后才入箱');
    await _waitFor(
      () => s.outbox.entries.any(
        (e) => e.resource == 'inbox' && e.id == saved.single.id,
      ),
      reason: '分享进入 outbox',
    );
    expect(saved.single.id, s.inbox.single['id']);
    expect(s.inbox.where((e) => e['source'] == 'share'), hasLength(1));
    expect(
      s.outbox.entries.where(
        (e) => e.resource == 'inbox' && e.id == saved.single.id,
      ),
      hasLength(1),
    );
    // 保存成功后已 ack 且清掉本机 pending 记录。
    expect(native.calls.where((m) => m == 'ackSharedText'), hasLength(1));
    expect(
      prefs.getString(
        AccountScope.scopedKey(
          'share_pending_draft_v1',
          AccountScope.scopeIdOf(scopeB),
        ),
      ),
      isNull,
    );

    // 同一分区重复通知、重复 consumeNow：不再消费、不再提示、不再建条。
    ready.ping();
    await watcher.consumeNow();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(saved, hasLength(1));
    expect(s.inbox, hasLength(1));
    expect(
      s.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );
    await _settle(s);
  });

  test('切号确认窗口：旧 remembered 身份不自动 flush、分享不误归旧号，确认新号后只归新号', () async {
    final prefs = await SharedPreferences.getInstance();
    final scopeA = scopeOf('u1');
    final scopeB = scopeOf('u2');
    final idA = AccountScope.scopeIdOf(scopeA);
    final idB = AccountScope.scopeIdOf(scopeB);

    // 旧账号 A 的分区与发件箱基线（不能被动到、更不能被自动发送）。
    final outboxAKey = AccountScope.scopedKey(kOutboxPrefsKey, idA);
    final legacyA = jsonEncode([
      {
        'op': 'upsert',
        'resource': 'todos',
        'id': 'a-old',
        'payload': {'id': 'a-old', 'title': 'A 的旧待办'},
        'status': 'pending',
      },
    ]);
    await prefs.setString(outboxAKey, legacyA);
    final cacheAKey = AccountScope.scopedKey('cache_inbox', idA);
    final legacyInboxA = jsonEncode([
      {'id': 'a-old', 'content': 'A 的旧收集', 'source': 'manual'},
    ]);
    await prefs.setString(cacheAKey, legacyInboxA);

    // 切号但尚未 /api/me 确认：confirmedIdentity 还是旧 remembered A（或 null），
    // 当前队列分区与新账号绑定在 B。
    final s = AppState()
      ..serverUrl = baseUrl
      ..apiKey = 'key-b'
      ..serverInstance = instanceId
      ..accountScopeKey = scopeB
      ..confirmedIdentity = identityOf('u1')
      ..initLocalReady = true;
    addTearDown(s.dispose);
    s.outbox.attach(
      prefs,
      storageKey: AccountScope.scopedKey(kOutboxPrefsKey, idB),
    );
    expect(s.canConsumeSharedText, isFalse);
    native.push('新账号的分享');

    // 走一次会触发 _optimisticUpsert + _flushOutboxInBackground 的本地写。
    await s.addTodo('确认前不发送');
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(s.outbox.isFlushing, isFalse, reason: '确认窗口内必须冻结自动 flush');
    expect(s.outbox.entries, isNotEmpty);
    expect(
      s.outbox.entries.every((e) => e.attempts == 0 && e.isPending),
      isTrue,
      reason: 'outbox 条目应保持原样未被尝试发送',
    );
    expect(s.inbox, isEmpty);
    expect(await s.consumeSharedTextToInboxWithId(), isNull);
    expect(native.calls, isEmpty);
    expect(native.drafts, hasLength(1));

    // 身份被完全清掉的片刻（saveConnection 已清 confirmedIdentity）：同样不得消费/自动 flush。
    s.confirmedIdentity = null;
    expect(s.canConsumeSharedText, isFalse);
    await s.addTodo('身份为空也不发送');
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(s.outbox.isFlushing, isFalse);
    expect(s.outbox.entries.every((e) => e.attempts == 0 && e.isPending), isTrue);
    expect(await s.consumeSharedTextToInboxWithId(), isNull);
    expect(native.calls, isEmpty);

    // /api/me 确认 B：身份与分区一致后，watcher 自动补消费。
    final ready = _ManualReadiness();
    addTearDown(ready.dispose);
    final saved = <String>[];
    final watcher = SharedTextInboxWatcher(
      consumeWithId: () => s.consumeSharedTextToInboxWithId(),
      onSavedWithId: (id, text) => saved.add(text),
      readyKey: () => s.shareReadyScopeKey,
      readiness: ready,
    )..attach();
    addTearDown(watcher.detach);
    s.confirmedIdentity = identityOf('u2');
    expect(s.canConsumeSharedText, isTrue);
    ready.ping();
    await _waitFor(
      () => saved.length == 1 && s.inbox.length == 1 && native.drafts.isEmpty,
      reason: '确认新账号后消费分享',
    );
    await _settle(s);

    // 分享只归新账号 B：B 的分区缓存与 outbox 有，A 的没有。
    expect(saved, ['新账号的分享']);
    final shareRow = s.inbox.singleWhere((e) => e['source'] == 'share');
    expect(shareRow['content'], '新账号的分享');
    expect(
      s.outbox.entries.any(
        (e) => e.resource == 'inbox' && e.id == shareRow['id'],
      ),
      isTrue,
    );
    expect(
      prefs.getString(AccountScope.scopedKey('cache_inbox', idB)) ?? '',
      contains('新账号的分享'),
    );
    expect(
      prefs.getString(AccountScope.scopedKey(kOutboxPrefsKey, idB)) ?? '',
      contains('新账号的分享'),
    );
    expect(
      prefs.getString(cacheAKey) ?? '',
      isNot(contains('新账号的分享')),
    );
    expect(
      prefs.getString(AccountScope.scopedKey(kOutboxPrefsKey, idA)) ?? '',
      isNot(contains('新账号的分享')),
    );
    // A 的旧队列与旧缓存原样保留。
    expect(prefs.getString(outboxAKey), legacyA);
    expect(prefs.getString(cacheAKey), legacyInboxA);
    expect(
      prefs.getString(
        AccountScope.scopedKey(
          'share_pending_draft_v1',
          AccountScope.scopeIdOf(scopeB),
        ),
      ),
      isNull,
    );
  });

  test('_saveCache 写 inbox 抛异常：watcher 不崩溃、回滚且草稿保留，重试成功只生成一条', () async {
    final store = await _useFlakyPrefs();
    store.failCacheInboxWrites = 1;
    final s = await readyState();
    final prefs = await SharedPreferences.getInstance();
    final pendingKey = AccountScope.scopedKey(
      'share_pending_draft_v1',
      AccountScope.scopeIdOf(scopeOf('u1')),
    );
    final cacheInboxKey = AccountScope.scopedKey(
      'cache_inbox',
      AccountScope.scopeIdOf(scopeOf('u1')),
    );
    native.push('缓存失败也要保留');
    final saved = <String>[];
    final watcher = SharedTextInboxWatcher(
      consumeWithId: () => s.consumeSharedTextToInboxWithId(),
      onSavedWithId: (id, text) => saved.add(text),
    )..attach();
    addTearDown(watcher.detach);

    // 第一次：缓存写失败 → 不抛出到测试（watcher 吞掉并记录日志）。
    await watcher.consumeNow();
    expect(saved, isEmpty, reason: '失败时不应触发已入箱提示');
    expect(s.inbox, isEmpty);
    expect(s.outbox.entries, isEmpty);
    expect(native.drafts, hasLength(1));
    expect(native.calls, isNot(contains('ackSharedText')));
    final pending =
        jsonDecode(prefs.getString(pendingKey)!) as Map<String, dynamic>;
    expect(pending['done'], isFalse);
    expect(pending['text'], '缓存失败也要保留');
    expect(pending['id'], native.drafts.single['id']);
    // 缓存里被回滚掉，不会留下「有收集箱条目但没有 outbox」的脏数据。
    expect(prefs.getString(cacheInboxKey) ?? '', isNot(contains('缓存失败也要保留')));

    // 第二次：同一草稿重试 → 成功且只有一条。
    await watcher.consumeNow();
    expect(saved, ['缓存失败也要保留']);
    expect(s.inbox.where((e) => e['source'] == 'share'), hasLength(1));
    expect(
      s.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );
    expect(native.drafts, isEmpty);
    expect(native.calls.where((m) => m == 'ackSharedText'), hasLength(1));
    expect(prefs.getString(pendingKey), isNull);
    expect(prefs.getString(cacheInboxKey) ?? '', contains('缓存失败也要保留'));
    await _settle(s);

    // 重复 consumeNow / resumed 不重复建条。
    await watcher.consumeNow();
    watcher.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(saved, hasLength(1));
    expect(s.inbox.where((e) => e['source'] == 'share'), hasLength(1));
    expect(
      s.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );
  });

  test('outbox enqueue 写盘抛异常：回滚内存/缓存、草稿可重试，最终只有一条', () async {
    final store = await _useFlakyPrefs();
    store.failOutboxWrites = 1;
    final s = await readyState();
    final prefs = await SharedPreferences.getInstance();
    final pendingKey = AccountScope.scopedKey(
      'share_pending_draft_v1',
      AccountScope.scopeIdOf(scopeOf('u1')),
    );
    final cacheInboxKey = AccountScope.scopedKey(
      'cache_inbox',
      AccountScope.scopeIdOf(scopeOf('u1')),
    );
    native.push('发件箱失败也要保留');
    final saved = <String>[];
    final watcher = SharedTextInboxWatcher(
      consumeWithId: () => s.consumeSharedTextToInboxWithId(),
      onSavedWithId: (id, text) => saved.add(text),
    )..attach();
    addTearDown(watcher.detach);

    await watcher.consumeNow();
    expect(saved, isEmpty);
    expect(s.inbox, isEmpty, reason: 'outbox 失败时内存 inbox 行应回滚');
    expect(s.outbox.entries, isEmpty, reason: '失败的 upsert 不应留在队列');
    expect(native.drafts, hasLength(1));
    expect(native.calls, isNot(contains('ackSharedText')));
    final pending =
        jsonDecode(prefs.getString(pendingKey)!) as Map<String, dynamic>;
    expect(pending['done'], isFalse);
    expect(pending['text'], '发件箱失败也要保留');
    // 缓存行也被回滚，重新加载时不会出现「本地有条目但队列空」的假已保存。
    expect(prefs.getString(cacheInboxKey) ?? '', isNot(contains('发件箱失败也要保留')));
    final outboxKey = AccountScope.scopedKey(
      kOutboxPrefsKey,
      AccountScope.scopeIdOf(scopeOf('u1')),
    );
    expect(prefs.getString(outboxKey) ?? '', isNot(contains('发件箱失败也要保留')));

    // 重试：成功入箱且只入队一条。
    await watcher.consumeNow();
    expect(saved, ['发件箱失败也要保留']);
    expect(s.inbox.where((e) => e['source'] == 'share'), hasLength(1));
    final queue = s.outbox.entries
        .where((e) => e.resource == 'inbox')
        .toList();
    expect(queue, hasLength(1));
    expect(queue.single.payload['content'], '发件箱失败也要保留');
    expect(queue.single.id, s.inbox.single['id']);
    expect(native.drafts, isEmpty);
    expect(native.calls.where((m) => m == 'ackSharedText'), hasLength(1));
    expect(prefs.getString(pendingKey), isNull);
    await _settle(s);

    // 即使此时队列条目因网络失败变成 failed/保留，重复 consume 也不会再加一条。
    await watcher.consumeNow();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(saved, hasLength(1));
    expect(
      s.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );
  });

  test('成功消费后 ack 清草稿；重复 consumeNow/resumed 不重复，新分享仍可再入一条', () async {
    final s = await readyState();
    final prefs = await SharedPreferences.getInstance();
    final pendingKey = AccountScope.scopedKey(
      'share_pending_draft_v1',
      AccountScope.scopeIdOf(scopeOf('u1')),
    );
    native.push('第一条分享');
    final saved = <String>[];
    final watcher = SharedTextInboxWatcher(
      consumeWithId: () => s.consumeSharedTextToInboxWithId(),
      onSavedWithId: (id, text) => saved.add(text),
    )..attach();
    addTearDown(watcher.detach);

    await watcher.consumeNow();
    expect(saved, ['第一条分享']);
    expect(native.drafts, isEmpty);
    expect(native.calls, contains('peekSharedText'));
    expect(native.calls.where((m) => m == 'ackSharedText'), hasLength(1));
    expect(prefs.getString(pendingKey), isNull);
    expect(s.inbox.single['id'], 'share-draft-1');
    expect(
      s.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );

    // 重复 consumeNow + resumed（无新草稿）→ 不新增、不重复提示。
    await watcher.consumeNow();
    watcher.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(saved, ['第一条分享']);
    expect(s.inbox, hasLength(1));
    expect(
      s.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );

    // 热启动：App 在后台又分享一条 → resumed 后再入一条，id 不同。
    native.push('第二条分享');
    watcher.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await _waitFor(
      () => saved.length == 2 && native.drafts.isEmpty,
      reason: '热启动第二条分享',
    );
    expect(saved, ['第一条分享', '第二条分享']);
    final shares = s.inbox.where((e) => e['source'] == 'share').toList();
    expect(shares, hasLength(2));
    expect(shares.map((e) => e['id']).toSet(), hasLength(2));
    expect(
      s.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(2),
    );
    await _settle(s);
  });

  test('进程被杀后冷启动：本机 pending 记录 + 原生持久草稿续做，仍然恰好一条', () async {
    final store = await _useFlakyPrefs();
    store.failCacheInboxWrites = 1;
    final s1 = await readyState();
    native.push('进程被杀也不丢');
    // 第一次保存失败：原生草稿与本机 pending 记录都还在。
    await expectLater(
      s1.consumeSharedTextToInboxWithId(),
      throwsA(isA<StateError>()),
    );
    expect(native.drafts, hasLength(1));
    expect(s1.inbox, isEmpty);

    // 模拟进程被杀后冷启动：清掉 Dart 静态 prefs 缓存，从持久 store 重新加载；
    // 原生侧草稿在本用例里保留在 fake 中（等价于原生 SharedPreferences 持久化）。
    SharedPreferences.resetStatic();
    final s2 = await readyState();
    final saved = <String>[];
    final watcher = SharedTextInboxWatcher(
      consumeWithId: () => s2.consumeSharedTextToInboxWithId(),
      onSavedWithId: (id, text) => saved.add(text),
    )..attach();
    addTearDown(watcher.detach);

    await watcher.consumeNow();
    expect(saved, ['进程被杀也不丢']);
    expect(s2.inbox.single['content'], '进程被杀也不丢');
    expect(s2.inbox.single['source'], 'share');
    expect(
      s2.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );
    expect(native.drafts, isEmpty);
    expect(native.calls.where((m) => m == 'ackSharedText'), hasLength(1));
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(
        AccountScope.scopedKey(
          'share_pending_draft_v1',
          AccountScope.scopeIdOf(scopeOf('u1')),
        ),
      ),
      isNull,
    );
    // 再重复消费不增加。
    await watcher.consumeNow();
    expect(saved, hasLength(1));
    expect(s2.inbox, hasLength(1));
    await _settle(s2);
  });

  test('冷启动时原生持久草稿尚未被消费：未确认不碰，确认就绪后只入箱一次', () async {
    native.push('冷启动原生草稿');
    final cold = AppState()
      ..serverUrl = baseUrl
      ..apiKey = 'key-u1'
      ..initLocalReady = true;
    addTearDown(cold.dispose);
    cold.outbox.bindEmpty();
    expect(await cold.consumeSharedTextToInboxWithId(), isNull);
    expect(cold.inbox, isEmpty);
    expect(native.calls, isEmpty, reason: '冷启动未确认阶段不 peek 原生草稿');
    expect(native.drafts, hasLength(1));

    // 模拟冷启动后重新加载（原生草稿仍持久化在 fake 中）。
    SharedPreferences.resetStatic();
    final warm = await readyState();
    final saved = <String>[];
    final watcher = SharedTextInboxWatcher(
      consumeWithId: () => warm.consumeSharedTextToInboxWithId(),
      onSavedWithId: (id, text) => saved.add(text),
    )..attach();
    addTearDown(watcher.detach);
    await watcher.consumeNow();
    expect(saved, ['冷启动原生草稿']);
    expect(warm.inbox.single['content'], '冷启动原生草稿');
    expect(warm.inbox.where((e) => e['source'] == 'share'), hasLength(1));
    expect(
      warm.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );
    expect(native.drafts, isEmpty);
    await _settle(warm);
  });

  test('旧原生通道兼容：仅 consumeSharedText 时仍返回文本并去空白入库，重复消费为 null', () async {
    native.legacyOnly = true;
    final s = await readyState();
    native.push('  https://example.com/legacy  ');
    final text = await s.consumeSharedTextToInbox();
    expect(text, 'https://example.com/legacy');
    expect(s.inbox.single['content'], 'https://example.com/legacy');
    expect(s.inbox.single['kind'], 'link');
    expect(s.inbox.single['source'], 'share');
    expect(s.outbox.entries.single.resource, 'inbox');
    expect(
      s.outbox.entries.single.payload['content'],
      'https://example.com/legacy',
    );
    expect(native.drafts, isEmpty);
    expect(native.calls, contains('peekSharedText'));
    expect(native.calls, contains('consumeSharedText'));
    expect(native.calls, isNot(contains('ackSharedText')));

    expect(await s.consumeSharedTextToInbox(), isNull);
    expect(s.inbox, hasLength(1));
    expect(
      s.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );
    await _settle(s);
  });

  test('旧通道下保存失败：文本由本机 pending 草稿保留，重试成功且只有一条', () async {
    final store = await _useFlakyPrefs();
    store.failCacheInboxWrites = 1;
    native.legacyOnly = true;
    final s = await readyState();
    native.push('旧通道失败保留');

    await expectLater(
      s.consumeSharedTextToInboxWithId(),
      throwsA(isA<StateError>()),
    );
    // 旧通道的 consume 已清空原生草稿，但文本已被本机 pending 草稿接住。
    expect(native.drafts, isEmpty);
    expect(s.inbox, isEmpty);
    expect(s.outbox.entries, isEmpty);

    final saved = await s.consumeSharedTextToInboxWithId();
    expect(saved?.text, '旧通道失败保留');
    expect(saved?.id, isNotEmpty);
    expect(s.inbox.where((e) => e['source'] == 'share'), hasLength(1));
    expect(
      s.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );
    expect(await s.consumeSharedTextToInboxWithId(), isNull);
    await _settle(s);
  });

  testWidgets('保存失败不弹已入箱提示；重试成功后提示与「查看」只出现一次', (tester) async {
    final scaffoldKey = GlobalKey<ScaffoldState>();
    var opened = 0;
    var calls = 0;
    final watcher = SharedTextInboxWatcher(
      consumeWithId: () async {
        calls++;
        if (calls == 1) throw StateError('injected save failure');
        return (id: 'inbox-retry', text: '重试成功');
      },
      onSavedWithId: (id, text) => showSharedSavedHintAfterFrame(
        scaffoldKey,
        onOpen: () => opened++,
      ),
    );
    addTearDown(watcher.detach);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(key: scaffoldKey, body: const SizedBox.shrink()),
      ),
    );

    // 第一次失败：不能有未捕获异常，也不弹提示。
    await watcher.consumeNow();
    await tester.pump();
    expect(find.text('已存入收集箱'), findsNothing);
    expect(find.text('查看'), findsNothing);

    // 重试成功：提示条出现且「查看」可点一次。
    await watcher.consumeNow();
    await tester.pump();
    // 第一帧注册提示 → 下一帧弹出并开始入场动画 → 再推进动画到完全可见。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 750));
    expect(find.text('已存入收集箱'), findsOneWidget);
    expect(find.text('查看'), findsOneWidget);
    await tester.tap(find.text('查看'));
    await tester.pump();
    expect(opened, 1);
  });

  test('saveConnection 切到新密钥后清除 remembered identity：确认前冷启动不自动 flush、不消费分享', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('server_url', baseUrl);
    await prefs.setString('api_key', 'key-u1');
    await AccountScope.rememberConfirmed(
      prefs,
      serverUrl: baseUrl,
      memberId: 'u1',
      instanceId: instanceId,
    );
    final oldScope = scopeOf('u1');
    final oldOutboxKey = AccountScope.scopedKey(
      kOutboxPrefsKey,
      AccountScope.scopeIdOf(oldScope),
    );
    final oldOutboxRaw = jsonEncode(<Map<String, dynamic>>[
      {
        'op': 'upsert',
        'resource': 'todos',
        'id': 'off-u1',
        'payload': {'id': 'off-u1', 'title': 'u1 的离线待办'},
        'status': 'pending',
      },
    ]);
    await prefs.setString(oldOutboxKey, oldOutboxRaw);

    // 旧账号已确认在线：内存状态与 outbox 都指向 u1 分区。
    final s1 = AppState()
      ..serverUrl = baseUrl
      ..apiKey = 'key-u1'
      ..serverInstance = instanceId
      ..accountScopeKey = oldScope
      ..confirmedIdentity = identityOf('u1');
    addTearDown(s1.dispose);
    s1.outbox.attach(prefs, storageKey: oldOutboxKey);
    expect(AccountScope.lastConfirmedFor(prefs, baseUrl)?.memberId, 'u1');
    native.push('切号窗口的分享');

    // 同入口换密钥（旧 key → 新 key）：保存连接后、/api/me 确认新身份前被杀。
    await s1.saveConnection(url: baseUrl, key: 'key-u2', confirmed: true);
    expect(s1.apiKey, 'key-u2');
    expect(s1.confirmedIdentity, isNull);
    expect(s1.accountScopeKey, isEmpty);
    expect(s1.outbox.isBoundEmpty, isTrue);
    expect(s1.canConsumeSharedText, isFalse);
    expect(
      AccountScope.lastConfirmedFor(prefs, baseUrl),
      isNull,
      reason: '换密钥后不得沿用旧账号的 remembered identity',
    );
    expect(prefs.getString(oldOutboxKey), oldOutboxRaw, reason: '旧 u1 队列原样保留');

    // 冷启动：只有新 key 与「该入口无确认身份」，服务端不可达（模拟 /api/me 尚未返回）。
    SharedPreferences.resetStatic();
    final cold = AppState();
    addTearDown(cold.dispose);
    await cold.init();
    expect(cold.apiKey, 'key-u2');
    expect(cold.confirmedIdentity, isNull);
    expect(cold.accountScopeKey, isEmpty);
    expect(cold.canConsumeSharedText, isFalse);
    expect(cold.shareReadyScopeKey, isNull);

    // 分享草稿留在原生，不 peek；旧 u1 的待发队列不因冷启动被自动补发。
    expect(await cold.consumeSharedTextToInboxWithId(), isNull);
    expect(cold.inbox, isEmpty);
    expect(native.drafts, hasLength(1));
    expect(
      native.calls.where(
        (m) =>
            m == 'peekSharedText' ||
            m == 'consumeSharedText' ||
            m == 'ackSharedText',
      ),
      isEmpty,
      reason: '未确认前不调用任何分享草稿通道（setReminders 等无关调用不计）',
    );
    expect(cold.outbox.entries, isEmpty, reason: '新 key 未确认前不加载/不补发旧 u1 队列');

    // 未确认期间新增的写只排队，不自动 flush。
    await cold.addTodo('确认前新增的待办');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(cold.outbox.isFlushing, isFalse);
    expect(cold.outbox.entries, hasLength(1));
    expect(cold.outbox.entries.single.attempts, 0, reason: '未确认身份前不得尝试发送');
    expect(
      prefs.getString(oldOutboxKey),
      oldOutboxRaw,
      reason: '冷启动与未确认期间旧 u1 队列保持不变',
    );

    // /api/me 确认新账号后：先前未消费的分享归新账号，旧 u1 队列仍不发出。
    cold
      ..confirmedIdentity = identityOf('u2')
      ..accountScopeKey = scopeOf('u2')
      ..serverInstance = instanceId;
    final newOutboxKey = AccountScope.scopedKey(
      kOutboxPrefsKey,
      AccountScope.scopeIdOf(scopeOf('u2')),
    );
    final prefs2 = await SharedPreferences.getInstance();
    cold.outbox.attach(prefs2, storageKey: newOutboxKey);
    expect(cold.canConsumeSharedText, isTrue);
    final saved = await cold.consumeSharedTextToInboxWithId();
    expect(saved?.text, '切号窗口的分享');
    expect(cold.inbox.single['content'], '切号窗口的分享');
    // 新账号分区里只有这条分享；旧 u1 队列未被搬动或补发。
    expect(
      cold.outbox.entries.where((e) => e.resource == 'inbox'),
      hasLength(1),
    );
    expect(
      cold.outbox.entries.any((e) => e.id == 'off-u1'),
      isFalse,
    );
    expect(native.drafts, isEmpty);
    expect(native.calls.where((m) => m == 'ackSharedText'), hasLength(1));
    await _settle(cold);
  });
}

Future<void> _waitFor(
  bool Function() condition, {
  String reason = 'condition',
  Duration timeout = const Duration(seconds: 10),
}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) {
      fail('waitFor timeout: $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// 等待成功入箱后的后台补发尝试结束（测试服务器地址不可达，条目仍保留在队列里）。
Future<void> _settle(AppState s) async {
  await Future<void>.delayed(const Duration(milliseconds: 20));
  await _waitFor(() => !s.outbox.isFlushing, reason: 'outbox flush settle');
  await Future<void>.delayed(const Duration(milliseconds: 20));
}

Future<_FlakyPrefsStore> _useFlakyPrefs() async {
  final store = _FlakyPrefsStore();
  SharedPreferencesStorePlatform.instance = store;
  SharedPreferences.resetStatic();
  await SharedPreferences.getInstance();
  return store;
}

class _ManualReadiness extends ChangeNotifier {
  void ping() => notifyListeners();
}

/// 假原生分享草稿库：新协议（peek/ack + 队列）或旧协议（仅一次性 consume）。
class _FakeNativeShareStore {
  _FakeNativeShareStore();

  bool legacyOnly = false;
  final List<Map<String, String>> drafts = <Map<String, String>>[];
  final List<String> calls = <String>[];
  int _seq = 0;

  void push(String text) {
    _seq++;
    drafts.add(<String, String>{'id': 'share-draft-$_seq', 'text': text});
  }

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'peekSharedText':
        if (legacyOnly || drafts.isEmpty) return null;
        return Map<String, String>.from(drafts.first);
      case 'ackSharedText':
        if (legacyOnly) return null;
        final id = call.arguments as String?;
        final before = drafts.length;
        drafts.removeWhere((d) => d['id'] == id);
        return drafts.length != before;
      case 'consumeSharedText':
        if (drafts.isEmpty) return null;
        return drafts.removeAt(0)['text'];
      default:
        return null;
    }
  }
}

/// 可注入写盘失败的内存 SharedPreferences store。
class _FlakyPrefsStore extends InMemorySharedPreferencesStore {
  _FlakyPrefsStore() : super.empty();

  int failCacheInboxWrites = 0;
  int failOutboxWrites = 0;
  final List<String> writeKeys = <String>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writeKeys.add(key);
    if (failCacheInboxWrites > 0 && key.contains('cache_inbox')) {
      failCacheInboxWrites--;
      throw StateError('injected cache_inbox write failure');
    }
    if (failOutboxWrites > 0 && key.endsWith('outbox_v1')) {
      failOutboxWrites--;
      throw StateError('injected outbox write failure');
    }
    return super.setValue(valueType, key, value);
  }
}
