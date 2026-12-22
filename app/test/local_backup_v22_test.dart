// v2.2 P0：本机完整备份（导出/校验/隔离恢复/合并/对账补发/游标/离线/媒体路径）测试。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/backup_models.dart';
import 'package:lifeos_app/services/family_chat_queue.dart';
import 'package:lifeos_app/services/local_backup_service.dart';
import 'package:lifeos_app/services/outbox.dart';
import 'package:lifeos_app/services/sync_toggles.dart';
import 'package:lifeos_app/utils/app_version.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _HttpError implements Exception {
  _HttpError(this.status, this.message);
  final int status;
  final String message;
}

/// 假 LifeOS 服务端：/api/me（带 instance/成员）、资源列表/单行/写入/删除、聊天消息。
class _FakeServer {
  _FakeServer(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  String instance = 'inst-a';
  String memberId = 'u1';
  String memberName = '小明';

  final Map<String, List<Map<String, dynamic>>> store = {};
  final Map<String, int> _seq = {};
  final Set<String> hiddenFromList = <String>{};
  final List<Map<String, dynamic>> requests = [];
  Completer<void>? holdMe;

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  int _bump(String resource) {
    final n = (_seq[resource] ?? 0) + 1;
    _seq[resource] = n;
    return n;
  }

  void seed(String resource, Map<String, dynamic> row) {
    store.putIfAbsent(resource, () => []).add(<String, dynamic>{
      ...row,
      'change_seq': _bump(resource),
    });
  }

  List<Map<String, dynamic>> liveRows(String resource) => (store[resource] ?? const [])
      .where((r) => r['deleted_at'] == null)
      .where((r) => !hiddenFromList.contains('$resource|${r['id']}'))
      .toList();

  List<Map<String, dynamic>> requestsTo(String method, String path) => requests
      .where((r) => r['method'] == method && r['path'] == path)
      .toList();

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final query = Map<String, String>.from(req.uri.queryParameters);
    final rawBody = await utf8.decoder.bind(req).join();
    Map<String, dynamic>? body;
    if (rawBody.trim().isNotEmpty) {
      try {
        body = Map<String, dynamic>.from(jsonDecode(rawBody) as Map);
      } catch (_) {}
    }
    requests.add(<String, dynamic>{
      'method': req.method,
      'path': path,
      'query': query,
      'body': body,
    });
    try {
      Map<String, dynamic> result;
      if (req.method == 'GET' && path == '/api/me') {
        final hold = holdMe;
        if (hold != null) await hold.future;
        result = {
          'member': {'id': memberId, 'name': memberName, 'role': 'member'},
          'instance': instance,
        };
      } else if (req.method == 'GET' && path == '/api/briefings/today') {
        result = {'briefing': null};
      } else if (req.method == 'GET' && path == '/api/family/members') {
        result = {'members': []};
      } else if (req.method == 'GET' && path == '/api/recycle') {
        result = {'items': [], 'has_more': false, 'next_cursor': null};
      } else if (req.method == 'PUT' && path.startsWith('/api/')) {
        final resource = path.substring('/api/'.length);
        final b = body ?? <String, dynamic>{};
        final rows = store.putIfAbsent(resource, () => []);
        final id = (b['id'] ?? '$resource-${_bump(resource)}').toString();
        final idx = rows.indexWhere((r) => r['id']?.toString() == id);
        final row = <String, dynamic>{
          ...?idx >= 0 ? rows[idx] : null,
          ...b,
          'id': id,
          'deleted_at': null,
          'change_seq': _bump(resource),
        };
        if (resource == 'messages') {
          row['owner_id'] ??= memberId;
        }
        if (idx >= 0) {
          rows[idx] = row;
        } else {
          rows.add(row);
        }
        result = {'ok': true, 'row': row};
      } else if (req.method == 'DELETE' && path.startsWith('/api/')) {
        final rest = path.substring('/api/'.length);
        final segs = rest.split('/');
        final resource = segs.first;
        final id = Uri.decodeComponent(segs.sublist(1).join('/'));
        final rows = store[resource] ?? const [];
        final idx = rows.indexWhere((r) => r['id']?.toString() == id);
        if (idx < 0 || rows[idx]['deleted_at'] != null) {
          throw _HttpError(404, 'not found');
        }
        rows[idx] = {
          ...rows[idx],
          'deleted_at': '2026-12-22T00:00:00.000Z',
          'change_seq': _bump(resource),
        };
        result = {'ok': true};
      } else if (req.method == 'GET' && path.startsWith('/api/')) {
        final rest = path.substring('/api/'.length);
        if (rest.contains('/')) {
          final segs = rest.split('/');
          final resource = segs.first;
          final id = Uri.decodeComponent(segs.sublist(1).join('/'));
          final rows = store[resource] ?? const [];
          final idx = rows.indexWhere((r) => r['id']?.toString() == id);
          if (idx < 0) throw _HttpError(404, 'not found');
          result = {'row': rows[idx]};
        } else {
          result = _getResource(rest, query);
        }
      } else {
        throw _HttpError(404, 'not found: ${req.method} $path');
      }
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(result));
    } on _HttpError catch (e) {
      req.response.statusCode = e.status;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'message': e.message}));
    } catch (e) {
      req.response.statusCode = 500;
      req.response.write(jsonEncode({'message': '$e'}));
    }
    await req.response.close();
  }

  Map<String, dynamic> _getResource(String resource, Map<String, String> query) {
    final afterRaw = query['after_seq'];
    if (afterRaw != null) {
      final after = int.tryParse(afterRaw) ?? 0;
      final all = (store[resource] ?? const <Map<String, dynamic>>[])
          .where((r) => ((r['change_seq'] as num?)?.toInt() ?? 0) > after)
          .where((r) => !hiddenFromList.contains('$resource|${r['id']}'))
          .toList()
        ..sort(
          (a, b) => ((a['change_seq'] as num).toInt())
              .compareTo((b['change_seq'] as num).toInt()),
        );
      final limit = int.tryParse(query['limit'] ?? '') ?? 500;
      final page = all.take(limit).toList();
      final hasMore = all.length > page.length;
      return {
        'items': page,
        'has_more': hasMore,
        'next_cursor':
            hasMore && page.isNotEmpty ? '${page.last['change_seq']}' : null,
        'next_seq': _seq[resource] ?? 0,
      };
    }
    return {'items': liveRows(resource), 'next_offset': null};
  }
}

Future<void> _waitFor(
  bool Function() cond, {
  Duration timeout = const Duration(seconds: 8),
  String reason = 'condition',
}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsedMilliseconds > timeout.inMilliseconds) {
      fail('waitFor timeout: $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
  await Future<void>.delayed(const Duration(milliseconds: 40));
}

void main() {
  late HttpServer server;
  late _FakeServer fake;
  late Directory tmp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SyncToggles.instance.load();
    tmp = Directory.systemTemp.createTempSync('lifeos_backup_v22_');
    FamilyChatMediaStore.rootOverride = Directory(
      '${tmp.path}${Platform.pathSeparator}chat_media',
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fake = _FakeServer(server);
  });

  tearDown(() async {
    FamilyChatMediaStore.rootOverride = null;
    await server.close(force: true);
    try {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<AppState> confirmedState({String key = 'key-a'}) async {
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = key;
    addTearDown(s.dispose);
    await s.syncAll();
    expect(s.accountScopeKey, isNotEmpty);
    return s;
  }

  Future<void> writeOutbox(AppState s, List<OutboxEntry> entries) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      s.outbox.storageKey,
      jsonEncode(entries.map((e) => e.toJson()).toList()),
    );
    s.outbox.attach(prefs, storageKey: s.outbox.storageKey);
  }

  Future<void> setDevicePrefs({
    String themeKey = 'indigo',
    bool darkMode = true,
    double fontScale = 1.15,
    String regionLabel = '北京',
    String regionProvince = '北京',
    String regionCity = 'Beijing',
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('theme_key', themeKey);
    await prefs.setBool('dark_mode', darkMode);
    await prefs.setDouble('font_scale', fontScale);
    await prefs.setString('region_label', regionLabel);
    await prefs.setString('region_province', regionProvince);
    await prefs.setString('region_city', regionCity);
    await prefs.setString('region_district', '');
    await prefs.setString('region_province_code', '');
    await prefs.setString('region_city_code', '');
    await prefs.setString('region_district_code', '');
    await prefs.setBool('show_ai_deals', false);
    await prefs.setBool('toggle_batch_pull_v1', false);
    await prefs.setString('home_display_density', 'comfortable');
    await prefs.setBool('feature_kitchen_enabled', true);
    await prefs.setBool('elder_font_boost', true);
    await prefs.setStringList('blocked_payment_keywords', <String>['abc']);
    // 敏感项：绝不能进入备份
    await prefs.setString('api_key', 'super-secret-key');
    await prefs.setString('server_url', 'http://secret-host.example');
    await prefs.setString('admin_key_vault_v1', '{"u1":"vault-secret-value"}');
    await prefs.setString('llm_api_key', 'llm-secret');
    await prefs.setString('byok_secret_token', 'token-secret');
  }

  Future<void> writeScopedCache(AppState s) async {
    final prefs = await SharedPreferences.getInstance();
    final sid = s.accountScopeId;
    await prefs.setString(
      AccountScope.scopedKey('cache_transactions', sid),
      jsonEncode([
        {'id': 'tx-1', 'title': '午餐', 'amount': 12.5},
      ]),
    );
    await prefs.setString(
      AccountScope.scopedKey('cache_todos', sid),
      jsonEncode([
        {'id': 'todo-cache-1', 'title': '缓存待办', 'is_completed': 0},
      ]),
    );
    await prefs.setString(
      AccountScope.scopedKey('sync_cursor_v1', sid),
      jsonEncode({'todos': 7, 'transactions': 3}),
    );
    await prefs.setString(
      AccountScope.scopedKey('payment_reviews_cache_v1', sid),
      jsonEncode([
        {'id': 'pr-1', 'amount': 9.9},
      ]),
    );
  }

  Future<File> writeChatMedia(AppState s, String name, List<int> bytes) async {
    final dir = FamilyChatMediaStore.memberDir(
      instanceId: s.chatInstanceId,
      memberId: 'u1',
    );
    await dir.create(recursive: true);
    final f = File('${dir.path}${Platform.pathSeparator}$name');
    await f.writeAsBytes(bytes, flush: true);
    return f;
  }

  Future<void> putChatEntry(AppState s, FamilyChatPending entry) async {
    final q = await FamilyChatQueue.load(s.chatInstanceId, 'u1');
    await q.put(entry);
  }

  test('1) 导出快照覆盖设置/缓存/队列/草稿/媒体/版本清单，且不含密钥', () async {
    final s = await confirmedState();
    await setDevicePrefs();
    await SyncToggles.instance.load();
    await writeScopedCache(s);
    final mediaBytes = List<int>.generate(32, (i) => i + 1);
    final mediaFile = await writeChatMedia(s, 'pending.jpg', mediaBytes);
    await writeOutbox(s, [
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'pending-1',
        payload: {'id': 'pending-1', 'title': '待发'},
        status: 'pending',
      ),
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'failed-1',
        payload: {'id': 'failed-1', 'title': '失败'},
        status: 'failed',
        attempts: 1,
        lastError: '422',
      ),
    ]);
    await putChatEntry(
      s,
      FamilyChatPending(
        id: 'chat-pending-1',
        content: '图片待发',
        createdAtLocal: '2026-12-22T01:00:00.000Z',
        status: FamilyChatStatus.pending,
        memberId: 'u1',
        instanceId: s.chatInstanceId,
        localMediaPath: mediaFile.path,
        attachmentId: 'att-1',
        mediaMime: 'image/jpeg',
      ),
    );
    await s.saveChatDraft('还没发出去的草稿');

    final snapshot = await s.captureLocalBackupSnapshot();
    expect(snapshot.inFlight, isFalse);
    final data = snapshot.data;
    expect(data['format'], 'lifeos_local_backup');
    expect(data['format_version'], 1);

    // 设置
    final settings = data['settings'] as Map<String, dynamic>;
    expect(settings['theme_key'], 'indigo');
    expect(settings['dark_mode'], true);
    expect(settings['font_scale'], 1.15);
    expect(settings['region_label'], '北京');
    expect(settings['home_display_density'], 'comfortable');
    expect(settings['feature_kitchen_enabled'], true);
    expect(settings['toggle_batch_pull_v1'], false);
    expect(settings['elder_font_boost'], true);
    expect(settings['blocked_payment_keywords'], <String>['abc']);
    expect(settings.containsKey('api_key'), isFalse);
    expect(settings.containsKey('server_url'), isFalse);

    // 分区缓存
    final scoped = data['scoped_prefs'] as Map<String, dynamic>;
    expect(scoped['cache_transactions'], contains('tx-1'));
    expect(scoped['sync_cursor_v1'], contains('todos'));
    expect(scoped['last_sync_time'], isNotNull);
    expect(scoped['cache_member_id'], 'u1');
    expect(scoped['payment_reviews_cache_v1'], contains('pr-1'));

    // 队列 / 草稿 / 媒体
    final outboxList = data['outbox'] as List;
    expect(outboxList, hasLength(2));
    expect(
      outboxList.map((e) => (e as Map)['status']).toSet(),
      {'pending', 'failed'},
    );
    final chatQueue = data['chat_queue'] as Map<String, dynamic>;
    expect((chatQueue['entries'] as List), hasLength(1));
    final drafts = data['chat_drafts'] as Map<String, dynamic>;
    expect(drafts.values, contains('还没发出去的草稿'));
    final media = data['media'] as List;
    expect(media, hasLength(1));
    expect(
      base64Decode((media.single as Map)['base64'] as String),
      mediaBytes,
    );

    // 版本清单与一致性指纹
    final manifest = data['version_manifest'] as Map<String, dynamic>;
    expect(manifest['app_version'], kAppVersion);
    expect(manifest['local_db_schema'], 2);
    expect(manifest['backup_format'], 1);
    expect((manifest['sync_toggles'] as Map)['toggle_batch_pull_v1'], false);
    expect(manifest['sync_cursor'], isA<Map>());
    expect(scoped['sync_cursor_v1'], contains('"todos":7'));
    final counts = manifest['counts'] as Map<String, dynamic>;
    expect(counts['transactions'], s.transactions.length);
    expect(counts['outbox_pending'], 1);
    expect(counts['outbox_failed'], 1);
    final info = data['snapshot'] as Map<String, dynamic>;
    expect(info['in_flight'], false);
    expect(info['data_change_tick'], s.dataChangeTick);
    expect((info['fingerprint'] as String), hasLength(64));
    expect((info['outbox_counts'] as Map)['pending'], 1);

    // 导出文件：校验和 + 不含任何密钥值/key 名
    final result = await LocalBackupService.exportBackup(
      snapshot,
      directory: '${tmp.path}/backups',
      now: DateTime(2026, 12, 22, 10, 11, 12),
    );
    final text = await File(result.filePath).readAsString();
    expect(result.fileName, 'lifeos_local_backup_20261222_101112.json');
    expect(result.checksum, hasLength(64));
    expect(result.mediaCount, 1);
    expect(text.contains('super-secret-key'), isFalse);
    expect(text.contains('vault-secret-value'), isFalse);
    expect(text.contains('llm-secret'), isFalse);
    expect(text.contains('token-secret'), isFalse);
    expect(text.contains('api_key'), isFalse);
    expect(text.contains('admin_key_vault'), isFalse);
    final parsed = await LocalBackupService.readBackupFile(result.filePath);
    expect(parsed.valid, isTrue, reason: parsed.error);
    expect(parsed.backup!.appVersion, kAppVersion);
    expect(parsed.backup!.memberId, 'u1');
    expect(parsed.backup!.scopeKey, s.accountScopeKey);
    expect(parsed.backup!.outbox, hasLength(2));
    expect(parsed.backup!.chatQueueCount, 1);
    expect(parsed.backup!.chatDrafts.values, contains('还没发出去的草稿'));

    final listed = await LocalBackupService.listBackups(
      directory: '${tmp.path}/backups',
    );
    expect(listed, hasLength(1));
    expect(listed.single.valid, isTrue);
    expect(listed.single.appVersion, kAppVersion);
    expect(listed.single.mediaCount, 1);
    expect(listed.single.outboxCount, 2);
  });

  test('2) 校验和：篡改一字节/版本过新/格式错误均拒绝', () async {
    final s = await confirmedState();
    await setDevicePrefs();
    final snapshot = await s.captureLocalBackupSnapshot();
    final result = await LocalBackupService.exportBackup(
      snapshot,
      directory: '${tmp.path}/backups',
    );
    final good = await LocalBackupService.readBackupFile(result.filePath);
    expect(good.valid, isTrue);
    final text = await File(result.filePath).readAsString();

    // 篡改 data 一处但不重算校验
    final env = jsonDecode(text) as Map<String, dynamic>;
    final data = env['data'] as Map<String, dynamic>;
    final settings = data['settings'] as Map<String, dynamic>;
    settings['theme_key'] = 'rose';
    final tamperedPath = '${tmp.path}/backups/tampered.json';
    await File(tamperedPath).writeAsString(jsonEncode(env));
    final tampered = await LocalBackupService.readBackupFile(tamperedPath);
    expect(tampered.valid, isFalse);
    expect(tampered.error, contains('校验'));

    // 自增一个字符也算篡改
    final text2 = text.replaceFirst('"theme_key":"indigo"', '"theme_key":"indigO"');
    expect(text2, isNot(text));
    final tampered2 = '${tmp.path}/backups/tampered2.json';
    await File(tampered2).writeAsString(text2);
    expect((await LocalBackupService.readBackupFile(tampered2)).valid, isFalse);

    // 格式版本过新
    final env3 = jsonDecode(text) as Map<String, dynamic>;
    env3['format_version'] = 99;
    final newerPath = '${tmp.path}/backups/newer.json';
    await File(newerPath).writeAsString(jsonEncode(env3));
    final newer = await LocalBackupService.readBackupFile(newerPath);
    expect(newer.valid, isFalse);
    expect(newer.error, contains('版本过新'));

    // 非备份 JSON
    final badPath = '${tmp.path}/backups/bad.json';
    await File(badPath).writeAsString('{"hello":1}');
    expect((await LocalBackupService.readBackupFile(badPath)).valid, isFalse);

    // AppState 也拒绝过新格式
    await expectLater(
      s.restoreLocalBackup(
        LocalBackupData({
          'format': 'lifeos_local_backup',
          'format_version': 99,
        }),
        reconcileWithServer: false,
      ),
      throwsFormatException,
    );
  });

  test('3) 隔离恢复演练：新设备恢复设置/缓存/游标/发件箱/聊天队列/草稿/媒体', () async {
    final a = await confirmedState();
    await setDevicePrefs();
    await writeScopedCache(a);
    final mediaBytes = List<int>.generate(48, (i) => (i * 7) % 256);
    final mediaFile = await writeChatMedia(a, 'photo_1.jpg', mediaBytes);
    await writeOutbox(a, [
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'pending-1',
        payload: {'id': 'pending-1', 'title': '待发'},
        status: 'pending',
      ),
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'failed-1',
        payload: {'id': 'failed-1', 'title': '失败'},
        status: 'failed',
        attempts: 1,
        lastError: '422',
      ),
    ]);
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'chat-pending-1',
        content: '图片待发',
        createdAtLocal: '2026-12-22T01:00:00.000Z',
        status: FamilyChatStatus.pending,
        memberId: 'u1',
        instanceId: a.chatInstanceId,
        localMediaPath: mediaFile.path,
        attachmentId: 'att-1',
        mediaMime: 'image/jpeg',
      ),
    );
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'chat-failed-1',
        content: '文字失败',
        createdAtLocal: '2026-12-22T01:01:00.000Z',
        status: FamilyChatStatus.failed,
        lastError: '网络错误',
        memberId: 'u1',
        instanceId: a.chatInstanceId,
      ),
    );
    await a.saveChatDraft('草稿内容');
    final backup = await a.captureLocalBackupSnapshot();
    final export = await LocalBackupService.exportBackup(
      backup,
      directory: '${tmp.path}/backups',
    );

    // 模拟换机：全新 prefs，A 的本机媒体文件也丢失
    SharedPreferences.setMockInitialValues({});
    await mediaFile.delete();
    expect(await mediaFile.exists(), isFalse);
    final b = await confirmedState();
    expect(b.accountScopeKey, a.accountScopeKey);
    final parsed = await LocalBackupService.readBackupFile(export.filePath);
    expect(parsed.valid, isTrue, reason: parsed.error);

    final res = await b.restoreLocalBackup(
      parsed.backup!,
      reconcileWithServer: false,
    );
    expect(res.accountMismatch, isFalse);
    expect(res.deferredOffline, isFalse);
    expect(res.settingsRestored, isTrue);
    expect(res.cursorKept, isTrue);
    expect(res.cursorCleared, isFalse);
    expect(res.outboxRestored, 2);
    expect(res.chatQueueRestored, 2);
    expect(res.draftsRestored, 1);
    expect(res.mediaRestored, 1);
    expect(res.mediaFailed, 0);

    // 设置
    expect(b.themeKey, 'indigo');
    expect(b.darkMode, isTrue);
    expect(b.fontScale, 1.15);
    expect(b.region.label, '北京');
    expect(b.showAiDeals, isFalse);
    expect(SyncToggles.instance.batchPull, isFalse);
    expect(SyncToggles.instance.valueOf('toggle_batch_pull_v1'), isFalse);

    // 缓存与游标（同账号同实例 → 保留）
    final prefs = await SharedPreferences.getInstance();
    final sid = b.accountScopeId;
    expect(
      prefs.getString(AccountScope.scopedKey('cache_transactions', sid)),
      contains('tx-1'),
    );
    expect(
      prefs.getString(AccountScope.scopedKey('cache_todos', sid)),
      contains('todo-cache-1'),
    );
    expect(
      jsonDecode(prefs.getString(AccountScope.scopedKey('sync_cursor_v1', sid))!),
      {'todos': 7, 'transactions': 3},
    );
    expect(
      prefs.getString(AccountScope.scopedKey('payment_reviews_cache_v1', sid)),
      contains('pr-1'),
    );
    expect(b.transactions.any((t) => t['id'] == 'tx-1'), isTrue);

    // 发件箱
    expect(
      b.outbox.entries.map((e) => '${e.id}:${e.status}').toSet(),
      {'pending-1:pending', 'failed-1:failed'},
    );

    // 聊天队列 + 媒体恢复
    final q = await FamilyChatQueue.load(b.chatInstanceId, 'u1');
    expect(
      q.entries.map((e) => e.id).toSet(),
      {'chat-pending-1', 'chat-failed-1'},
    );
    final pendingEntry = q.byId('chat-pending-1')!;
    final restoredFile = File(pendingEntry.localMediaPath!);
    expect(await restoredFile.exists(), isTrue,
        reason: 'path=${pendingEntry.localMediaPath}');
    expect(await restoredFile.readAsBytes(), mediaBytes);
    expect(FamilyChatMediaStore.isManaged(pendingEntry.localMediaPath!), isTrue);
    expect(q.byId('chat-failed-1')!.status, FamilyChatStatus.failed);

    // 草稿
    expect(await b.loadChatDraft(), '草稿内容');
  });

  test('4) 账号不一致：仅恢复设置，业务数据跳过并标记 accountMismatch', () async {
    final a = await confirmedState();
    await setDevicePrefs();
    await writeScopedCache(a);
    await writeOutbox(a, [
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'pending-1',
        payload: {'id': 'pending-1', 'title': '待发'},
      ),
    ]);
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'chat-1',
        content: '消息',
        createdAtLocal: '2026-12-22T01:00:00.000Z',
        memberId: 'u1',
        instanceId: a.chatInstanceId,
      ),
    );
    await a.saveChatDraft('A 的草稿');
    final backup = await a.captureLocalBackupSnapshot();

    SharedPreferences.setMockInitialValues({});
    fake.memberId = 'u2';
    fake.memberName = '小红';
    final b = await confirmedState(key: 'key-c');
    expect(b.accountScopeKey, isNot(backup.scopeKey));

    final res = await b.restoreLocalBackup(
      LocalBackupData(Map<String, dynamic>.from(backup.data)),
      reconcileWithServer: true,
    );
    expect(res.accountMismatch, isTrue);
    expect(res.settingsCount, greaterThan(0));
    expect(res.scopedPrefsRestored, 0);
    expect(res.outboxRestored, 0);
    expect(res.chatQueueRestored, 0);
    expect(res.draftsRestored, 0);
    expect(res.mediaRestored, 0);
    expect(res.reconcile, isNull);
    expect(res.deferredOffline, isFalse);

    // 设置恢复
    expect(b.themeKey, 'indigo');
    expect(b.fontScale, 1.15);
    // 业务数据未导入
    expect(b.outbox.entries, isEmpty);
    final q = await FamilyChatQueue.load(b.chatInstanceId, 'u2');
    expect(q.entries, isEmpty);
    expect(await b.loadChatDraft(), '');
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(
        AccountScope.scopedKey('cache_transactions', b.accountScopeId),
      ),
      isNot(contains('tx-1')),
      reason: '账号不同的业务缓存不导入（可能只是本机同步写入的空缓存）',
    );
  });

  test('5) 合并策略：本机较新的 outbox/队列/草稿优先，备份独有项补回', () async {
    final a = await confirmedState();
    await writeOutbox(a, [
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'shared-1',
        payload: {'id': 'shared-1', 'title': '备份旧值'},
      ),
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'backup-only',
        payload: {'id': 'backup-only', 'title': '备份独有'},
      ),
    ]);
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'chat-shared',
        content: '备份内容',
        createdAtLocal: '2026-12-22T01:00:00.000Z',
        memberId: 'u1',
        instanceId: a.chatInstanceId,
      ),
    );
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'chat-backup-only',
        content: '备份独有消息',
        createdAtLocal: '2026-12-22T01:01:00.000Z',
        memberId: 'u1',
        instanceId: a.chatInstanceId,
      ),
    );
    await a.saveChatDraft('备份草稿');
    final backup = await a.captureLocalBackupSnapshot();

    SharedPreferences.setMockInitialValues({});
    final b = await confirmedState();
    await writeOutbox(b, [
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'shared-1',
        payload: {'id': 'shared-1', 'title': '本机新值'},
      ),
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'current-only',
        payload: {'id': 'current-only', 'title': '本机独有'},
      ),
    ]);
    await putChatEntry(
      b,
      FamilyChatPending(
        id: 'chat-shared',
        content: '本机新内容',
        createdAtLocal: '2026-12-22T02:00:00.000Z',
        memberId: 'u1',
        instanceId: b.chatInstanceId,
      ),
    );
    await b.saveChatDraft('本机草稿');

    final res = await b.restoreLocalBackup(
      LocalBackupData(Map<String, dynamic>.from(backup.data)),
      reconcileWithServer: false,
    );
    expect(res.outboxKeptCurrent, 1);
    expect(res.outboxRestored, 1);
    expect(res.chatQueueKeptCurrent, 1);
    expect(res.chatQueueRestored, 1);
    expect(res.draftsKeptCurrent, 1);
    expect(res.draftsRestored, 0);

    final byId = {for (final e in b.outbox.entries) e.id: e};
    expect(byId.keys.toSet(), {'shared-1', 'current-only', 'backup-only'});
    expect(byId['shared-1']!.payload['title'], '本机新值');
    expect(byId['backup-only']!.payload['title'], '备份独有');

    final q = await FamilyChatQueue.load(b.chatInstanceId, 'u1');
    expect(q.byId('chat-shared')!.content, '本机新内容');
    expect(q.byId('chat-backup-only')!.content, '备份独有消息');
    expect(await b.loadChatDraft(), '本机草稿');
  });

  test('6) 对账与补发：已确认不重发、缺行补发、差异标冲突、删除核对、聊天核对', () async {
    fake.seed('todos', {'id': 'eq-1', 'title': '相同', 'is_completed': 0});
    fake.seed('todos', {'id': 'diff-1', 'title': '服务端版本', 'is_completed': 0});
    fake.seed('todos', {'id': 'active-1', 'title': '待删除', 'is_completed': 0});
    fake.seed('messages', {
      'id': 'msg-eq',
      'content': '已送达',
      'owner_id': 'u1',
      'image_url': null,
    });
    fake.seed('messages', {
      'id': 'msg-diff',
      'content': '服务端已有',
      'owner_id': 'u1',
      'image_url': null,
    });
    // msg-diff 不出现在增量列表里（只有单行 GET 能查到），用于验证冲突项不被列表误删。
    fake.hiddenFromList.add('messages|msg-diff');

    final a = await confirmedState();
    await writeOutbox(a, [
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'eq-1',
        payload: {'id': 'eq-1', 'title': '相同', 'is_completed': 0},
      ),
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'absent-1',
        payload: {'id': 'absent-1', 'title': '新待办', 'is_completed': 0},
      ),
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'diff-1',
        payload: {'id': 'diff-1', 'title': '本地旧版本', 'is_completed': 0},
      ),
      OutboxEntry(op: 'delete', resource: 'todos', id: 'gone-1'),
      OutboxEntry(op: 'delete', resource: 'todos', id: 'active-1'),
    ]);
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'msg-eq',
        content: '已送达',
        createdAtLocal: '2026-12-22T01:00:00.000Z',
        memberId: 'u1',
        instanceId: a.chatInstanceId,
      ),
    );
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'msg-absent',
        content: '新消息',
        createdAtLocal: '2026-12-22T01:01:00.000Z',
        memberId: 'u1',
        instanceId: a.chatInstanceId,
      ),
    );
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'msg-diff',
        content: '本地不同',
        createdAtLocal: '2026-12-22T01:02:00.000Z',
        memberId: 'u1',
        instanceId: a.chatInstanceId,
      ),
    );
    final backup = await a.captureLocalBackupSnapshot();

    SharedPreferences.setMockInitialValues({});
    final b = await confirmedState();
    expect(b.accountScopeKey, a.accountScopeKey);
    // 清空请求记录，便于只检查恢复后的对账/补发行为
    fake.requests.clear();

    final res = await b.restoreLocalBackup(
      LocalBackupData(Map<String, dynamic>.from(backup.data)),
      reconcileWithServer: true,
    );
    final rec = res.reconcile;
    expect(rec, isNotNull);
    expect(rec!.deferredOffline, isFalse);
    expect(rec.outboxConfirmedSkipped, 2, reason: 'eq-1 相同 + gone-1 已不存在');
    expect(rec.outboxQueued, 2, reason: 'absent-1 + active-1（diff-1 计入冲突）');
    expect(rec.outboxConflicts, 1, reason: 'diff-1 服务端不同版本');
    expect(rec.chatConfirmedSkipped, 1, reason: 'msg-eq 已匹配');
    expect(rec.chatQueued, 1, reason: 'msg-absent 待补发');
    expect(rec.chatConflicts, 1, reason: 'msg-diff 内容不同');
    expect(rec.syncRan, isTrue);

    // 等聊天补发完成
    await _waitFor(
      () =>
          (fake.store['messages'] ?? []).any((r) => r['id'] == 'msg-absent'),
      reason: 'msg-absent 补发成功',
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // 发件箱 PUT/DELETE 核对
    final putTodoIds = fake
        .requestsTo('PUT', '/api/todos')
        .map((r) => (r['body'] as Map)['id'].toString())
        .toList();
    expect(putTodoIds.where((id) => id == 'absent-1'), hasLength(1));
    expect(putTodoIds.contains('eq-1'), isFalse, reason: '服务端已相同的 upsert 不重发');
    expect(putTodoIds.contains('diff-1'), isFalse, reason: '冲突项不自动覆盖');
    expect(
      fake.requestsTo('DELETE', '/api/todos/active-1'),
      hasLength(1),
      reason: '活跃行需要继续删除',
    );
    expect(
      fake.requestsTo('DELETE', '/api/todos/gone-1'),
      isEmpty,
      reason: '已不存在的删除不重发',
    );
    // 聊天 PUT 核对
    final putMessageIds = fake
        .requestsTo('PUT', '/api/messages')
        .map((r) => (r['body'] as Map)['id'].toString())
        .toList();
    expect(putMessageIds.where((id) => id == 'msg-absent'), hasLength(1));
    expect(putMessageIds.contains('msg-eq'), isFalse);
    expect(putMessageIds.contains('msg-diff'), isFalse);

    // 最终队列状态：冲突项保留并标记失败；已确认/已补发项出队
    final outboxById = {for (final e in b.outbox.entries) e.id: e};
    expect(outboxById.keys.toList(), ['diff-1']);
    expect(outboxById['diff-1']!.status, 'failed');
    expect(outboxById['diff-1']!.lastError, contains('导入对账'));

    await Future<void>.delayed(const Duration(milliseconds: 100));
    final q = await FamilyChatQueue.load(b.chatInstanceId, 'u1');
    expect(q.entries.map((e) => e.id).toList(), ['msg-diff']);
    expect(q.entries.single.status, FamilyChatStatus.failed);
    expect(q.entries.single.rejected, isTrue);
    expect(q.entries.single.lastError, contains('导入对账'));
  });

  test('7) 游标水位：服务端实例不同 → 清除恢复游标并保留缓存；实例相同 → 保留', () async {
    fake.instance = 'inst-a';
    final a = await confirmedState();
    await writeScopedCache(a);
    final backup = await a.captureLocalBackupSnapshot();
    expect(
      (backup.data['scoped_prefs'] as Map)['sync_cursor_v1'],
      contains('todos'),
    );

    // 同账号（同入口+成员）但服务端实例不同
    SharedPreferences.setMockInitialValues({});
    fake.instance = 'inst-b';
    final b = await confirmedState();
    expect(b.accountScopeKey, isNot(backup.scopeKey));
    expect(b.accountScopeKey.split('|').last, 'u1');

    final res = await b.restoreLocalBackup(
      LocalBackupData(Map<String, dynamic>.from(backup.data)),
      reconcileWithServer: false,
    );
    expect(res.accountMismatch, isFalse, reason: '同入口+同成员视为同账号');
    expect(res.cursorCleared, isTrue);
    expect(res.cursorKept, isFalse);
    expect(res.scopedPrefsRestored, greaterThan(0));

    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(AccountScope.scopedKey('sync_cursor_v1', b.accountScopeId)),
      isNull,
      reason: '实例不同：恢复的游标必须清掉，下次全量重建',
    );
    expect(
      prefs.getString(
        AccountScope.scopedKey('cache_transactions', b.accountScopeId),
      ),
      contains('tx-1'),
      reason: '缓存保留',
    );
    expect(b.transactions.any((t) => t['id'] == 'tx-1'), isTrue);
  });

  test('8) 离线导入：对账延后且队列原样保留（不删除待发项）', () async {
    final a = await confirmedState();
    await writeScopedCache(a);
    await writeOutbox(a, [
      OutboxEntry(
        op: 'upsert',
        resource: 'todos',
        id: 'pending-1',
        payload: {'id': 'pending-1', 'title': '待发'},
      ),
    ]);
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'chat-offline-1',
        content: '离线待发',
        createdAtLocal: '2026-12-22T01:00:00.000Z',
        memberId: 'u1',
        instanceId: a.chatInstanceId,
      ),
    );
    await a.saveChatDraft('离线草稿');
    final backup = await a.captureLocalBackupSnapshot();
    final backupScopeId = AccountScope.scopeIdOf(backup.scopeKey);

    SharedPreferences.setMockInitialValues({});
    final b = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = ''; // 未配置，离线
    addTearDown(b.dispose);
    final res = await b.restoreLocalBackup(
      LocalBackupData(Map<String, dynamic>.from(backup.data)),
      reconcileWithServer: true,
    );
    expect(res.accountMismatch, isFalse);
    expect(res.deferredOffline, isTrue);
    expect(res.reconcile, isNotNull);
    expect(res.reconcile!.deferredOffline, isTrue);
    expect(res.reconcile!.outboxConfirmedSkipped, 0);
    expect(res.reconcile!.chatConfirmedSkipped, 0);
    expect(res.reconcile!.syncRan, isFalse);
    expect(res.appliedToMemory, isFalse);

    // 离线：待发/聊天队列/草稿已写入备份分区，等待下次确认身份后挂载
    final prefs = await SharedPreferences.getInstance();
    final outboxRaw = prefs.getString(
      AccountScope.scopedKey(kOutboxPrefsKey, backupScopeId),
    );
    expect(outboxRaw, isNotNull);
    final outboxParsed = jsonDecode(outboxRaw!) as List;
    expect(outboxParsed, hasLength(1));
    expect((outboxParsed.single as Map)['id'], 'pending-1');
    final queueKey = FamilyChatQueue.storageKeyFor(
      a.chatInstanceId,
      'u1',
    );
    final queueRaw = prefs.getString(queueKey);
    expect(queueRaw, isNotNull);
    expect((jsonDecode(queueRaw!) as List), hasLength(1));
    expect(
      prefs.getString(FamilyChatQueue.draftKeyFor(a.chatInstanceId, 'u1')),
      '离线草稿',
    );
    expect(
      prefs.getString(
        AccountScope.scopedKey('cache_transactions', backupScopeId),
      ),
      contains('tx-1'),
    );

    // 直接调用对账：离线返回 deferred 且不改任何队列
    final deferred = await b.reconcileRestoredQueues();
    expect(deferred.deferredOffline, isTrue);
    expect(
      prefs.getString(AccountScope.scopedKey(kOutboxPrefsKey, backupScopeId)),
      outboxRaw,
    );
  });

  test('9) 媒体路径净化：.. 与受管根目录外路径被安全重建，不写到根目录外', () async {
    final a = await confirmedState();
    final bytes1 = [1, 2, 3, 4, 5];
    final bytes2 = [9, 8, 7, 6];
    final outsideAbs = '${tmp.path}${Platform.pathSeparator}outside${Platform.pathSeparator}escape2.jpg';
    await writeOutbox(a, const []);
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'chat-escape-1',
        content: '越权路径一',
        createdAtLocal: '2026-12-22T01:00:00.000Z',
        memberId: 'u1',
        instanceId: a.chatInstanceId,
        localMediaPath: '../escape1.jpg',
        attachmentId: 'att-esc1',
        mediaMime: 'image/jpeg',
      ),
    );
    await putChatEntry(
      a,
      FamilyChatPending(
        id: 'chat-escape-2',
        content: '越权路径二',
        createdAtLocal: '2026-12-22T01:01:00.000Z',
        memberId: 'u1',
        instanceId: a.chatInstanceId,
        localMediaPath: outsideAbs,
        attachmentId: 'att-esc2',
        mediaMime: 'image/png',
      ),
    );
    final snapshot = await a.captureLocalBackupSnapshot();
    expect(snapshot.data['media'], isEmpty, reason: '源文件不存在时只记录跳过');

    // 手工构造带越权路径与有效 base64 的备份数据（重新导出会重算校验和）
    final data = Map<String, dynamic>.from(snapshot.data);
    final queue = Map<String, dynamic>.from(data['chat_queue'] as Map);
    final entries = (queue['entries'] as List)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
    for (final e in entries) {
      if (e['id'] == 'chat-escape-1') e['localMediaPath'] = '../escape1.jpg';
      if (e['id'] == 'chat-escape-2') e['localMediaPath'] = outsideAbs;
    }
    queue['entries'] = entries;
    data['chat_queue'] = queue;
    data['media'] = [
      {
        'path': '../escape1.jpg',
        'filename': '../escape1.jpg',
        'bytes': bytes1.length,
        'size': bytes1.length,
        'mime': 'image/jpeg',
        'base64': base64Encode(bytes1),
      },
      {
        'path': outsideAbs,
        'filename': 'escape2.jpg',
        'bytes': bytes2.length,
        'size': bytes2.length,
        'mime': 'image/png',
        'base64': base64Encode(bytes2),
      },
    ];
    data['media_skipped'] = [];
    final forged = LocalBackupSnapshot(
      data: data,
      capturedAt: DateTime.now().toUtc(),
      inFlight: false,
    );
    final export = await LocalBackupService.exportBackup(
      forged,
      directory: '${tmp.path}/backups',
    );
    final parsed = await LocalBackupService.readBackupFile(export.filePath);
    expect(parsed.valid, isTrue, reason: parsed.error);

    SharedPreferences.setMockInitialValues({});
    final b = await confirmedState();
    final res = await b.restoreLocalBackup(
      parsed.backup!,
      reconcileWithServer: false,
    );
    expect(res.mediaRestored, 2);
    expect(res.mediaFailed, 0);
    expect(res.mediaRewritten, 2);

    // 伪造的 data 中 media 两条都被安全重建到受管媒体目录
    final root = FamilyChatMediaStore.root.path;
    // 根目录外不得出现任何写入文件
    expect(File(outsideAbs).existsSync(), isFalse);
    expect(File('../escape1.jpg').existsSync(), isFalse);
    final memberDir = FamilyChatMediaStore.memberDir(
      instanceId: b.chatInstanceId,
      memberId: 'u1',
    );
    final restoredFiles = await memberDir
        .list()
        .where((e) => e is File)
        .cast<File>()
        .toList();
    expect(restoredFiles, hasLength(2));
    final allBytes = <List<int>>[];
    for (final f in restoredFiles) {
      expect(FamilyChatMediaStore.isManaged(f.path), isTrue);
      expect(f.path.startsWith(root), isTrue);
      expect(f.path.contains('..'), isFalse);
      allBytes.add(await f.readAsBytes());
    }
    expect(
      allBytes.any((bts) => bts.length == bytes1.length && bts.first == 1),
      isTrue,
      reason: 'bytes1 已重建到受管目录',
    );
    expect(
      allBytes.any((bts) => bts.length == bytes2.length && bts.first == 9),
      isTrue,
      reason: 'bytes2 已重建到受管目录',
    );

    // 队列条目的路径被改写到受管目录内
    final q = await FamilyChatQueue.load(b.chatInstanceId, 'u1');
    for (final e in q.entries.where((e) => e.id.startsWith('chat-escape-'))) {
      final p = e.localMediaPath ?? '';
      expect(p, isNotEmpty);
      expect(FamilyChatMediaStore.isManaged(p), isTrue, reason: p);
      expect(p.contains('..'), isFalse);
    }
  });

  test('10) 同步/写入进行中捕获：等待或标记 inFlight；导出后写入使指纹变化（可检测过期）', () async {
    final s = AppState()
      ..serverUrl = fake.baseUrl
      ..apiKey = 'key-a';
    addTearDown(s.dispose);
    fake.holdMe = Completer<void>();
    final syncFut = s.syncAll();
    await _waitFor(() => s.isSyncing, reason: 'sync started');
    final sw = Stopwatch()..start();
    final busySnap = await s.captureLocalBackupSnapshot(
      quiescenceTimeout: const Duration(milliseconds: 150),
    );
    sw.stop();
    expect(busySnap.inFlight, isTrue);
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(120));
    expect((busySnap.data['snapshot'] as Map)['in_flight'], true);
    final hold = fake.holdMe;
    fake.holdMe = null;
    hold!.complete();
    await syncFut;
    expect(s.isSyncing, isFalse);

    final quietSnap = await s.captureLocalBackupSnapshot();
    expect(quietSnap.inFlight, isFalse);

    // 导出后写入：dataChangeTick / 指纹变化，用户可据此判断快照是否过期
    await s.upsertLocalResource('todos', {'id': 'after-1', 'title': '导出后写入'});
    await s.waitForLocalQuiescence();
    final laterSnap = await s.captureLocalBackupSnapshot();
    expect(laterSnap.dataChangeTick, greaterThan(quietSnap.dataChangeTick));
    expect(laterSnap.fingerprint, isNot(quietSnap.fingerprint));
    expect(quietSnap.fingerprint, hasLength(64));
    expect(laterSnap.fingerprint, hasLength(64));
    final counts = (laterSnap.data['version_manifest'] as Map)['counts'] as Map;
    expect(counts['todos'], greaterThanOrEqualTo(1));
    expect(
      (laterSnap.data['snapshot'] as Map)['data_change_tick'],
      laterSnap.dataChangeTick,
    );
  });
}
