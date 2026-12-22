// LifeOS v1.7 C3 媒体可靠发送测试（假 HttpServer 实现 /api/uploads + /api/messages）。
// 覆盖：选图先压缩并复制到私有目录、预览确认/取消（Widget 测试）、取消不产生待发、
// 确认后才入队、入队即持久化并可重建恢复（杀进程）、上传失败重试复用同消息 ID/同附件、
// 上传成功但消息提交失败只补提交（不重复上传、不重复建消息）、已上传待提交恢复只补提交、
// 本机文件丢失标失败并可重新选图/清理、删除本地清理私有文件。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/family_chat_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/family_chat_queue.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 1x1 透明 PNG（用于验证真实图片文件可被暂存/解码/预览）。
final List<int> _pngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

class _FakeMediaApi {
  HttpServer? _server;
  final List<Map<String, dynamic>> puts = [];
  final List<Map<String, dynamic>> uploads = [];
  final List<String> paths = [];
  final Map<String, Map<String, dynamic>> stored = {};
  int failPutRemaining = 0;
  int failPutStatus = 500;
  int failUploadRemaining = 0;
  int failUploadStatus = 400;
  Completer<void>? uploadGate;
  String ownerId = 'mem1';
  String authorName = '小明';
  int _seq = 0;
  int _tick = 0;

  int get port => _server!.port;
  String get baseUrl => 'http://127.0.0.1:$port';

  int getCount() => paths.where((p) => p == 'GET /api/messages').length;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handle);
  }

  Future<void> close() async {
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _handle(HttpRequest req) async {
    final text = await utf8.decoder.bind(req).join();
    final body = text.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(text) as Map<String, dynamic>;
    final path = req.uri.path;
    paths.add('${req.method} $path');
    req.response.headers.contentType = ContentType.json;

    if (path == '/api/uploads' && req.method == 'POST') {
      uploads.add(body);
      final gate = uploadGate;
      if (gate != null) await gate.future;
      if (failUploadRemaining > 0) {
        failUploadRemaining--;
        req.response.statusCode = failUploadStatus;
        req.response.write(jsonEncode({'error': '图片上传失败'}));
        await req.response.close();
        return;
      }
      final mime = body['mime']?.toString() ?? 'image/jpeg';
      final ext = mime == 'image/png'
          ? 'png'
          : (mime == 'image/webp' ? 'webp' : 'jpg');
      final filename = 'up_${uploads.length}.$ext';
      req.response.statusCode = 201;
      req.response.write(jsonEncode({
        'filename': filename,
        'url': '/api/uploads/$filename',
        'size': 0,
      }));
      await req.response.close();
      return;
    }

    if (path == '/api/messages' && req.method == 'PUT') {
      puts.add(body);
      final owner = ownerId;
      final author = authorName;
      if (failPutRemaining > 0) {
        failPutRemaining--;
        req.response.statusCode = failPutStatus;
        req.response.write(jsonEncode({'error': '保存失败'}));
        await req.response.close();
        return;
      }
      final id = body['id'].toString();
      final existing = stored[id];
      final stamp =
          DateTime.utc(2026, 12, 20, 5, 0, _tick++).toIso8601String();
      final row = <String, dynamic>{
        ...?existing,
        'id': id,
        'seq': existing?['seq'] ?? (++_seq),
        'owner_id': existing?['owner_id'] ?? owner,
        'author_name': existing?['author_name'] ?? author,
        'content': body.containsKey('content')
            ? body['content']
            : existing?['content'],
        'image_url': body.containsKey('image_url')
            ? body['image_url']
            : existing?['image_url'],
        'is_pinned': body.containsKey('is_pinned')
            ? (body['is_pinned'] == 1 ? 1 : 0)
            : (existing?['is_pinned'] ?? 0),
        'created_at': existing?['created_at'] ?? stamp,
        'updated_at': stamp,
      };
      stored[id] = row;
      req.response.statusCode = existing == null ? 201 : 200;
      req.response.write(jsonEncode({
        'resource': 'messages',
        'id': id,
        'action': existing == null ? 'inserted' : 'updated',
        'updated_at': stamp,
        'row': row,
      }));
      await req.response.close();
      return;
    }

    if (path == '/api/messages' && req.method == 'GET') {
      final rows = stored.values.toList();
      req.response.write(jsonEncode({
        'resource': 'messages',
        'count': rows.length,
        'cursor': null,
        'rows': rows,
        'next_offset': null,
      }));
      await req.response.close();
      return;
    }

    req.response.statusCode = 404;
    req.response.write(jsonEncode({'error': 'not_found'}));
    await req.response.close();
  }
}

Future<void> _waitFor(bool Function() cond, {String? reason}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 6));
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待超时：${reason ?? '条件未满足'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

AppState _newState(_FakeMediaApi api, {String memberId = 'mem1', String name = '小明'}) {
  return AppState()
    ..serverUrl = api.baseUrl
    ..apiKey = 'test-key'
    ..currentMember = {'id': memberId, 'name': name, 'role': 'member'};
}

Map<String, dynamic> _row(AppState s, String id) =>
    s.messages.firstWhere((m) => m['id']?.toString() == id);

Directory _freshRoot() {
  // 返回的是临时“相册”目录（src 子目录放源文件）；受管理的私有媒体根目录
  // 是它下面的 managed/ 子目录，确保“相册原图”位于托管目录之外。
  final base = Directory.systemTemp.createTempSync('lifeos_chat_media_v17_');
  final managed = Directory('${base.path}${Platform.pathSeparator}managed');
  FamilyChatMediaStore.rootOverride = managed;
  addTearDown(() async {
    FamilyChatMediaStore.rootOverride = null;
    try {
      if (base.existsSync()) base.deleteSync(recursive: true);
    } catch (_) {}
  });
  return base;
}

/// 在私有目录之外造一个“相册/相机临时文件”，返回其路径。
File _sourceFile(Directory root, String name, List<int> bytes) {
  final dir = Directory('${root.path}${Platform.pathSeparator}src')
    ..createSync(recursive: true);
  final f = File('${dir.path}${Platform.pathSeparator}$name');
  f.writeAsBytesSync(bytes, flush: true);
  return f;
}

Future<FamilyChatStagedMedia> _stage(
  AppState state,
  File src, {
  String? mime,
}) {
  return FamilyChatMediaStore.stage(
    sourcePath: src.path,
    fileNameHint: src.uri.pathSegments.last,
    mime: mime,
    instanceId: state.chatInstanceId,
    memberId: state.chatMemberId,
  );
}

/// 读取持久化队列的原始 JSON（不经过 load 的状态归一），模拟“磁盘上此刻的内容”。
Future<List<dynamic>> _rawQueue(AppState state) async {
  final prefs = await SharedPreferences.getInstance();
  final raw = prefs.getString(
    FamilyChatQueue.storageKeyFor(state.serverUrl, state.chatMemberId),
  );
  if (raw == null || raw.isEmpty) return const [];
  return jsonDecode(raw) as List<dynamic>;
}

Future<void> _persist(
  String instanceUrl,
  String memberId,
  FamilyChatPending entry,
) async {
  final q = await FamilyChatQueue.load(instanceUrl, memberId);
  await q.put(entry);
}

/// flutter_test 默认把所有 HttpClient 请求拦截成 400；本文件用真实本地 HttpServer
/// 模拟上传/消息接口，因此每个用例前恢复真实网络实现（只访问 127.0.0.1）。
class _RealHttpOverrides extends HttpOverrides {}

void main() {
  setUp(() {
    HttpOverrides.global = _RealHttpOverrides();
  });

  group('v1.7 C3 媒体存储 FamilyChatMediaStore', () {
    test('stage 复制到应用私有目录（同字节、按实例/成员隔离、记录 MIME/附件 ID/尺寸），discard 只清理托管文件', () async {
      final root = _freshRoot();
      final src = _sourceFile(root, 'album.png', _pngBytes);
      const instA = 'http://127.0.0.1:9/';
      const instB = 'http://127.0.0.1:10';
      final a1 = await FamilyChatMediaStore.stage(
        sourcePath: src.path,
        instanceId: instA,
        memberId: 'mem1',
        fileNameHint: 'album.png',
      );
      final a2 = await FamilyChatMediaStore.stage(
        sourcePath: src.path,
        instanceId: instA,
        memberId: 'mem2',
        fileNameHint: 'album.png',
      );
      final b1 = await FamilyChatMediaStore.stage(
        sourcePath: src.path,
        instanceId: instB,
        memberId: 'mem1',
        fileNameHint: 'album.png',
      );
      // 复制到了各自 实例+成员 的私有子目录，而不是继续引用相册临时路径。
      expect(a1.localPath, isNot(src.path));
      expect(a1.localPath, startsWith(FamilyChatMediaStore.memberDir(instanceId: instA, memberId: 'mem1').path));
      expect(a2.localPath, startsWith(FamilyChatMediaStore.memberDir(instanceId: instA, memberId: 'mem2').path));
      expect(b1.localPath, startsWith(FamilyChatMediaStore.memberDir(instanceId: instB, memberId: 'mem1').path));
      expect({a1.localPath, a2.localPath, b1.localPath}.length, 3);
      expect(File(a1.localPath).readAsBytesSync(), _pngBytes);
      expect(a1.mime, 'image/png');
      expect(a1.attachmentId, isNotEmpty);
      expect(a1.attachmentId, isNot(a2.attachmentId));
      expect(a1.bytes, _pngBytes.length);
      // 1x1 PNG：解码成功时尺寸应为 1x1（无引擎能力时为 null，不阻塞）。
      if (a1.width != null) expect(a1.width, 1);
      expect(FamilyChatMediaStore.normalizeMime('image/heic', pathHint: 'x.png'), 'image/png');
      expect(FamilyChatMediaStore.normalizeMime(null, pathHint: 'x.jpg'), 'image/jpeg');
      expect(FamilyChatMediaStore.normalizeMime(null, pathHint: 'x.webp'), 'image/webp');
      expect(FamilyChatMediaStore.normalizeMime('image/tiff', pathHint: 'x.bin'), 'image/jpeg');
      // 源相册文件不被管理：discard 必须忽略（不能误删原图）。
      await FamilyChatMediaStore.discard(src.path);
      expect(src.existsSync(), isTrue);
      await FamilyChatMediaStore.discard(a1.localPath);
      expect(a1.localPath, isNot(src.path));
      expect(File(a1.localPath).existsSync(), isFalse);
      expect(File(a2.localPath).existsSync(), isTrue);
      expect(File(b1.localPath).existsSync(), isTrue);
      expect(await FamilyChatMediaStore.exists(a1.localPath), isFalse);
      expect(await FamilyChatMediaStore.exists(a2.localPath), isTrue);
    });

    test('FamilyChatPending 媒体字段 JSON 往返不丢（本地路径/附件 ID/MIME/宽高/远端文件名/上传次数）', () {
      const e = FamilyChatPending(
        id: 'm1',
        content: '说明',
        imageUrl: '/api/uploads/u.jpg',
        createdAtLocal: '2026-12-20T05:00:00.000Z',
        status: FamilyChatStatus.failed,
        attempt: 2,
        uploadAttempt: 1,
        lastError: '未确认发送成功',
        memberId: 'mem1',
        instanceId: 'http://127.0.0.1:9',
        localMediaPath: '/data/media/m1.jpg',
        attachmentId: 'att-1',
        mediaMime: 'image/jpeg',
        mediaWidth: 800,
        mediaHeight: 600,
        remoteFilename: 'u.jpg',
      );
      final back = FamilyChatPending.fromJson(jsonDecode(jsonEncode(e.toJson())));
      expect(back, isNotNull);
      expect(back!.localMediaPath, '/data/media/m1.jpg');
      expect(back.attachmentId, 'att-1');
      expect(back.mediaMime, 'image/jpeg');
      expect(back.mediaWidth, 800);
      expect(back.mediaHeight, 600);
      expect(back.remoteFilename, 'u.jpg');
      expect(back.uploadAttempt, 1);
      expect(back.imageUrl, '/api/uploads/u.jpg');
      expect(back.status, FamilyChatStatus.failed);
      expect(back.isImage, isTrue);
      expect(back.needsMediaUpload, isFalse);
      expect(back.mediaAspectRatio, closeTo(800 / 600, 0.0001));
      // 只有本地引用、尚未上传：需要先上传附件。
      expect(e.copyWith(clearImageUrl: true).needsMediaUpload, isTrue);
      // 旧版本（无媒体字段）的持久化记录仍可恢复。
      final legacy = FamilyChatPending.fromJson({
        'id': 'old-1',
        'content': '旧文字',
        'createdAtLocal': '2026-12-20T05:00:00.000Z',
        'status': 'pending',
        'memberId': 'mem1',
        'instanceId': 'http://127.0.0.1:9',
      });
      expect(legacy!.isImage, isFalse);
      expect(legacy.localMediaPath, isNull);
      expect(legacy.uploadAttempt, 0);
    });
  });

  group('v1.7 C3 图片发送队列（入队/上传/提交/重试/恢复）', () {
    test('确认后入队：先落盘并立即显示本机图片行（带比例），再上传；上传成功才带同一 ID 提交消息，服务端有该 ID 即视为已发送', () async {
      _freshRoot();
      SharedPreferences.setMockInitialValues({});
      final api = _FakeMediaApi();
      await api.start();
      addTearDown(api.close);
      final state = _newState(api);
      final src = _sourceFile(
        Directory(FamilyChatMediaStore.root.path),
        'park.jpg',
        utf8.encode('fake-jpeg-bytes-for-park-photo-0123456789'),
      );
      final media = await _stage(state, src);
      final gate = Completer<void>();
      api.uploadGate = gate;

      // 未确认前：不入队、不产生消息行。
      expect(state.messages, isEmpty);
      expect((await _rawQueue(state)), isEmpty);

      final posting = state.postFamilyMessage(
        '周末公园',
        localMediaPath: media.localPath,
        attachmentId: media.attachmentId,
        mediaMime: media.mime,
        mediaWidth: 800,
        mediaHeight: 600,
      );
      await _waitFor(() => state.messages.isNotEmpty, reason: '入队后立即出现本机占位行');
      // 占位行同步出现，上传请求由异步发送流程发起，等它真正到达本地服务端。
      await _waitFor(() => api.uploads.length == 1, reason: '已开始上传附件');
      expect(api.puts, isEmpty, reason: '附件未上传成功前不提交消息');

      final id = state.messages.single['id'].toString();
      var row = state.messages.single;
      expect(row['_local_pending'], isTrue);
      expect(row['_local_status'], FamilyChatStatus.uploading);
      expect(row['_local_media_path'], media.localPath, reason: '气泡用本机引用展示');
      expect(row['_local_media_mime'], media.mime);
      expect(row['_local_media_width'], 800);
      expect(row['_local_media_height'], 600);
      expect(row['_local_attachment_id'], media.attachmentId);
      expect(row['image_url'], isNull, reason: '上传完成前没有远端地址');
      expect(row['content'], '周末公园');
      expect(row['owner_id'], 'mem1');
      expect(File(media.localPath).existsSync(), isTrue, reason: '私有目录引用可恢复');
      // 入队即持久化：磁盘上此刻已有带本机路径与附件 ID 的在途记录。
      final raw = await _rawQueue(state);
      expect(raw.length, 1);
      expect(raw.single['id'], id);
      expect(raw.single['status'], FamilyChatStatus.uploading);
      expect(raw.single['localMediaPath'], media.localPath);
      expect(raw.single['attachmentId'], media.attachmentId);
      expect(raw.single['mediaWidth'], 800);
      expect(raw.single['mediaHeight'], 600);

      // 上传途中刷新（服务端还没有该消息）：本地行及其本机引用必须保留在末尾。
      await state.refreshMessages();
      expect(state.messages.length, 1);
      row = _row(state, id);
      expect(row['_local_pending'], isTrue);
      expect(row['_local_media_path'], media.localPath);
      expect(row['image_url'], isNull);

      // 放行上传：成功后先持久化 URL，再用同一消息 ID 提交。
      api.uploadGate = null;
      gate.complete();
      await posting;
      await _waitFor(() => state.messages.single['_local_pending'] != true,
          reason: '服务端确认后行转为已发送');

      expect(api.uploads.length, 1);
      expect(api.puts.length, 1);
      final put = api.puts.single;
      expect(put['id'], id, reason: '消息沿用入队时的 ID');
      expect(put['content'], '周末公园');
      expect(put['image_url'], '/api/uploads/up_1.jpg');
      expect(put['is_pinned'], 0);
      expect(api.stored.length, 1);
      expect(api.stored[id]!['image_url'], '/api/uploads/up_1.jpg');

      row = state.messages.single;
      expect(state.messages.length, 1);
      expect(row['id'], id);
      expect(row['_local_pending'], isNot(true));
      expect(row['image_url'], '/api/uploads/up_1.jpg');
      expect(row['content'], '周末公园');
      expect(row['author_name'], '小明');
      expect(row['owner_id'], 'mem1');
      expect(row.values.any((v) => v.toString().startsWith('_local_')), isFalse);
      // 已发送后队列清空（持久化也清空）。
      expect(await _rawQueue(state), isEmpty);
      // 上传给服务端的正是私有目录里的那份字节，MIME 与原图一致。
      expect(api.uploads.single['mime'], 'image/jpeg');
      expect(base64Decode(api.uploads.single['image_base64'].toString()),
          File(media.localPath).readAsBytesSync());
    });

    test('上传失败（明确拒绝）：标失败保留行/本机引用/说明；重试复用同一消息 ID 与同一附件，成功后仅一条消息', () async {
      _freshRoot();
      SharedPreferences.setMockInitialValues({});
      final api = _FakeMediaApi();
      await api.start();
      addTearDown(api.close);
      api.failUploadRemaining = 1;
      api.failUploadStatus = 400;
      final state = _newState(api);
      final src = _sourceFile(
        Directory(FamilyChatMediaStore.root.path),
        'a.jpg',
        utf8.encode('fake-jpeg-bytes-upload-failure-0123456789'),
      );
      final media = await _stage(state, src);

      await state.postFamilyMessage(
        '第一次上传会失败',
        localMediaPath: media.localPath,
        attachmentId: media.attachmentId,
        mediaMime: media.mime,
        mediaWidth: 640,
        mediaHeight: 480,
      );

      final id = state.messages.single['id'].toString();
      expect(state.messages.length, 1);
      var row = state.messages.single;
      expect(row['id'], id);
      expect(row['_local_pending'], isTrue);
      expect(row['_local_status'], FamilyChatStatus.failed);
      expect(row['_local_media_path'], media.localPath);
      expect(row['image_url'], isNull);
      expect(row['_local_error'].toString(), contains('图片上传失败'));
      expect(api.uploads.length, 1);
      expect(api.puts, isEmpty, reason: '上传失败不提交消息');
      expect(api.stored, isEmpty);
      expect(File(media.localPath).existsSync(), isTrue, reason: '失败保留本机引用');
      var raw = await _rawQueue(state);
      expect(raw.length, 1);
      expect(raw.single['id'], id);
      expect(raw.single['status'], FamilyChatStatus.failed);
      expect(raw.single['localMediaPath'], media.localPath);
      expect(raw.single['imageUrl'], isNull);
      expect(raw.single['uploadAttempt'], 0);

      // 重试：同一消息 ID、同一附件 ID、同一本地文件重传；不新增行、不新建 ID。
      await state.retryFamilyMessage(id);
      expect(api.uploads.length, 2, reason: '重试只重传同一个附件，没有额外上传');
      expect(api.uploads[0]['image_base64'], api.uploads[1]['image_base64']);
      expect(api.uploads[0]['mime'], api.uploads[1]['mime']);
      expect(api.puts.length, 1);
      expect(api.puts.single['id'], id);
      expect(api.puts.single['image_url'], '/api/uploads/up_2.jpg');
      expect(api.stored.length, 1);

      row = _row(state, id);
      expect(state.messages.length, 1, reason: '重试后仍只有一行');
      expect(row['_local_pending'], isNot(true));
      expect(row['image_url'], '/api/uploads/up_2.jpg');
      expect(await _rawQueue(state), isEmpty);
    });

    test('上传成功但消息提交失败：URL 先落盘；重试只补消息提交（不再上传、同一 ID 幂等，仅一条消息）', () async {
      _freshRoot();
      SharedPreferences.setMockInitialValues({});
      final api = _FakeMediaApi();
      await api.start();
      addTearDown(api.close);
      api.failPutRemaining = 1;
      api.failPutStatus = 500;
      final state = _newState(api);
      final src = _sourceFile(
        Directory(FamilyChatMediaStore.root.path),
        'b.jpg',
        utf8.encode('fake-jpeg-bytes-submit-failure-0123456789'),
      );
      final media = await _stage(state, src);

      await state.postFamilyMessage(
        '图说',
        localMediaPath: media.localPath,
        attachmentId: media.attachmentId,
        mediaMime: media.mime,
      );

      final id = state.messages.single['id'].toString();
      expect(api.uploads.length, 1);
      expect(api.puts.length, 1);
      expect(api.puts.single['id'], id);
      expect(api.puts.single['image_url'], '/api/uploads/up_1.jpg');
      expect(api.stored, isEmpty, reason: '第一次提交失败，服务端还没有消息');
      expect(api.getCount(), greaterThanOrEqualTo(1), reason: '结果不明先按 ID 核对');

      var row = _row(state, id);
      expect(state.messages.length, 1);
      expect(row['_local_pending'], isTrue);
      expect(row['_local_status'], FamilyChatStatus.failed);
      expect(row['image_url'], '/api/uploads/up_1.jpg', reason: '已上传的远端地址保留在行上');
      expect(row['_local_media_path'], media.localPath);
      expect(row['content'], '图说');
      // 上传结果（URL/文件名/次数）已落盘：重启后也不需要重新上传。
      final raw = await _rawQueue(state);
      expect(raw.length, 1);
      expect(raw.single['id'], id);
      expect(raw.single['status'], FamilyChatStatus.failed);
      expect(raw.single['imageUrl'], '/api/uploads/up_1.jpg');
      expect(raw.single['remoteFilename'], 'up_1.jpg');
      expect(raw.single['uploadAttempt'], 1);
      expect(raw.single['localMediaPath'], media.localPath);
      expect(raw.single['attachmentId'], media.attachmentId);

      // 重试：只补消息提交，附件不重传。
      await state.retryFamilyMessage(id);
      expect(api.uploads.length, 1, reason: '附件已上传成功，重试不得重复上传');
      expect(api.puts.length, 2);
      expect(api.puts[1]['id'], id, reason: '复用同一消息 ID');
      expect(api.puts[1]['image_url'], '/api/uploads/up_1.jpg');
      expect(api.puts[1]['content'], '图说');
      expect(api.stored.length, 1);

      row = _row(state, id);
      expect(state.messages.length, 1, reason: '同一 ID 合并不出现第二行');
      expect(row['_local_pending'], isNot(true));
      expect(row['image_url'], '/api/uploads/up_1.jpg');
      expect(await _rawQueue(state), isEmpty);
    });

    test('杀进程恢复：重建 AppState 从持久化队列恢复（上传中→本地待发），本机引用仍可展示，flush 以同一 ID/同一附件继续发送', () async {
      _freshRoot();
      SharedPreferences.setMockInitialValues({});
      final api = _FakeMediaApi();
      await api.start();
      addTearDown(api.close);
      final instance = api.baseUrl;
      // 被杀进程前：记录已落盘（含本机路径、附件 ID、宽高、状态 uploading），
      // 请求还停在 /api/uploads 途中，从未提交过消息。
      final src = _sourceFile(
        Directory(FamilyChatMediaStore.root.path),
        'c.jpg',
        utf8.encode('fake-jpeg-bytes-crash-recovery-0123456789'),
      );
      const id = '11111111-1111-4111-8111-111111111111';
      final media = await FamilyChatMediaStore.stage(
        sourcePath: src.path,
        fileNameHint: 'c.jpg',
        mime: 'image/jpeg',
        attachmentId: 'att-crash-1',
        instanceId: FamilyChatQueue.normalizeInstance(instance),
        memberId: 'mem1',
      );
      await _persist(
        instance,
        'mem1',
        FamilyChatPending(
          id: id,
          content: '重启后继续发的图',
          createdAtLocal: '2026-12-20T05:00:00.000Z',
          status: FamilyChatStatus.uploading,
          attempt: 1,
          memberId: 'mem1',
          instanceId: instance,
          localMediaPath: media.localPath,
          attachmentId: media.attachmentId,
          mediaMime: media.mime,
          mediaWidth: 800,
          mediaHeight: 600,
        ),
      );

      // “重启”：全新 AppState（内存为空，SharedPreferences 与私有文件仍在）。
      final state = _newState(api);
      expect(state.messages, isEmpty);
      await state.refreshMessages();

      expect(state.messages.length, 1);
      var row = state.messages.single;
      expect(row['id'], id);
      expect(row['_local_pending'], isTrue);
      expect(row['_local_status'], FamilyChatStatus.pending,
          reason: '重启后 uploading 归一为本地待发');
      expect(row['_local_media_path'], media.localPath,
          reason: '本地引用仍在 → 恢复图片气泡');
      expect(File(row['_local_media_path'].toString()).existsSync(), isTrue);
      expect(row['image_url'], isNull);
      expect(row['content'], '重启后继续发的图');
      expect(row['_local_media_width'], 800);
      expect(row['_local_media_height'], 600);
      expect(api.uploads, isEmpty, reason: '仅刷新不会自动上传');

      // 恢复后继续发送：同一消息 ID、同一附件 ID/本地文件。
      state.flushPendingChatMessages();
      await _waitFor(
        () => state.messages.isNotEmpty && state.messages.single['_local_pending'] != true,
        reason: '恢复后的图片待发项自动补发成功',
      );
      expect(api.uploads.length, 1);
      expect(api.puts.length, 1);
      expect(api.puts.single['id'], id);
      expect(api.puts.single['image_url'], '/api/uploads/up_1.jpg');
      expect(api.puts.single['content'], '重启后继续发的图');
      expect(api.stored.length, 1);
      expect(api.stored[id]!['image_url'], '/api/uploads/up_1.jpg');
      row = state.messages.single;
      expect(state.messages.length, 1);
      expect(row['id'], id);
      expect(row['image_url'], '/api/uploads/up_1.jpg');
      expect(row['_local_pending'], isNot(true));
      expect(await _rawQueue(state), isEmpty);
    });

    test('恢复已上传但未提交的记录：刷新后显示远端地址与本机图，重试只提交消息、不再上传', () async {
      _freshRoot();
      SharedPreferences.setMockInitialValues({});
      final api = _FakeMediaApi();
      await api.start();
      addTearDown(api.close);
      final instance = api.baseUrl;
      final state0 = _newState(api);
      final src = _sourceFile(
        Directory(FamilyChatMediaStore.root.path),
        'd.jpg',
        utf8.encode('fake-jpeg-bytes-uploaded-only-0123456789'),
      );
      final media = await _stage(state0, src);
      const id = '22222222-2222-4222-8222-222222222222';
      await _persist(
        instance,
        'mem1',
        FamilyChatPending(
          id: id,
          content: '图已上传，消息没提交',
          imageUrl: '/api/uploads/preexisting.jpg',
          remoteFilename: 'preexisting.jpg',
          uploadAttempt: 1,
          attempt: 2,
          createdAtLocal: '2026-12-20T05:00:00.000Z',
          status: FamilyChatStatus.failed,
          lastError: '未确认发送成功，可点重试再发一次',
          memberId: 'mem1',
          instanceId: instance,
          localMediaPath: media.localPath,
          attachmentId: media.attachmentId,
          mediaMime: media.mime,
        ),
      );

      final state = _newState(api);
      await state.refreshMessages();
      expect(state.messages.length, 1);
      var row = state.messages.single;
      expect(row['id'], id);
      expect(row['_local_pending'], isTrue);
      expect(row['_local_status'], FamilyChatStatus.failed);
      expect(row['image_url'], '/api/uploads/preexisting.jpg');
      expect(row['_local_media_path'], media.localPath);
      expect(row['_local_attempt'], 2);

      await state.retryFamilyMessage(id);
      expect(api.uploads, isEmpty, reason: '附件已上传成功：重试不得重新上传');
      expect(api.puts.length, 1);
      expect(api.puts.single['id'], id);
      expect(api.puts.single['image_url'], '/api/uploads/preexisting.jpg');
      expect(api.stored.length, 1);
      expect(api.stored[id]!['image_url'], '/api/uploads/preexisting.jpg');
      row = state.messages.single;
      expect(state.messages.length, 1);
      expect(row['_local_pending'], isNot(true));
      expect(row['image_url'], '/api/uploads/preexisting.jpg');
      expect(await _rawQueue(state), isEmpty);
    });

    test('本机文件丢失：自动标记失败（不上传、不建消息），保留行并提供重新选图（同一消息 ID 重发）与删除本地清理', () async {
      _freshRoot();
      SharedPreferences.setMockInitialValues({});
      final api = _FakeMediaApi();
      await api.start();
      addTearDown(api.close);
      final instance = api.baseUrl;
      final root = Directory(FamilyChatMediaStore.root.path);
      final missingPath = '${root.path}${Platform.pathSeparator}lost${Platform.pathSeparator}gone.jpg';
      const id = '33333333-3333-4333-8333-333333333333';
      await _persist(
        instance,
        'mem1',
        FamilyChatPending(
          id: id,
          content: '原图丢了',
          createdAtLocal: '2026-12-20T05:00:00.000Z',
          status: FamilyChatStatus.pending,
          memberId: 'mem1',
          instanceId: instance,
          localMediaPath: missingPath,
          attachmentId: 'att-lost',
          mediaMime: 'image/jpeg',
          mediaWidth: 800,
          mediaHeight: 600,
        ),
      );

      final state = _newState(api);
      await state.refreshMessages();
      expect(state.messages.single['_local_media_path'], missingPath);
      state.flushPendingChatMessages();
      await _waitFor(
        () => state.messages.isNotEmpty && state.messages.single['_local_status'] == FamilyChatStatus.failed,
        reason: '本机文件丢失标记为发送失败',
      );
      expect(api.uploads, isEmpty, reason: '文件不存在不发起上传');
      expect(api.puts, isEmpty);
      expect(api.stored, isEmpty);
      var row = state.messages.single;
      expect(row['id'], id);
      expect(row['_local_pending'], isTrue);
      expect(row['_local_media_path'], missingPath);
      expect(row['image_url'], isNull);
      expect(row['_local_error'].toString(), contains('本地图片已丢失'));
      var raw = await _rawQueue(state);
      expect(raw.length, 1);
      expect(raw.single['status'], FamilyChatStatus.failed);
      expect(raw.single['localMediaPath'], missingPath);

      // 重新选图：新图暂存到私有目录，写回同一条队列记录（同一消息 ID），再重发。
      final replacementSrc = _sourceFile(root, 'new.png', _pngBytes);
      final replacement = await FamilyChatMediaStore.stage(
        sourcePath: replacementSrc.path,
        fileNameHint: 'new.png',
        mime: 'image/png',
        instanceId: state.chatInstanceId,
        memberId: state.chatMemberId,
      );
      await state.replaceLocalChatMedia(
        id,
        localMediaPath: replacement.localPath,
        attachmentId: replacement.attachmentId,
        mediaMime: replacement.mime,
        mediaWidth: replacement.width,
        mediaHeight: replacement.height,
      );
      row = _row(state, id);
      expect(state.messages.length, 1);
      expect(row['_local_status'], FamilyChatStatus.pending);
      expect(row['_local_media_path'], replacement.localPath);
      expect(row['_local_attachment_id'], replacement.attachmentId);
      expect(row['image_url'], isNull, reason: '换图后重置远端地址，需要重新上传');
      expect(row['_local_error'], isNull);
      raw = await _rawQueue(state);
      expect(raw.single['id'], id);
      expect(raw.single['localMediaPath'], replacement.localPath);
      expect(raw.single['attachmentId'], replacement.attachmentId);
      expect(raw.single['imageUrl'], isNull);
      expect(raw.single['mediaMime'], 'image/png');

      await state.retryFamilyMessage(id);
      expect(api.uploads.length, 1);
      expect(api.uploads.single['mime'], 'image/png');
      expect(api.puts.length, 1);
      expect(api.puts.single['id'], id, reason: '重新选图后仍复用同一消息 ID');
      expect(api.puts.single['image_url'], '/api/uploads/up_1.png');
      expect(api.puts.single['content'], '原图丢了');
      expect(api.stored.length, 1);
      expect(api.stored.keys.single, id);
      row = state.messages.single;
      expect(state.messages.length, 1);
      expect(row['_local_pending'], isNot(true));
      expect(row['image_url'], '/api/uploads/up_1.png');
      expect(row['_local_media_path'], isNull, reason: '确认后不再带本机暂存标记');
      expect(await _rawQueue(state), isEmpty);
    });

    test('删除本地待发/失败图片：移除行、队列记录与私有目录里的本机文件', () async {
      _freshRoot();
      SharedPreferences.setMockInitialValues({});
      final api = _FakeMediaApi();
      await api.start();
      addTearDown(api.close);
      api.failUploadRemaining = 1;
      api.failUploadStatus = 400;
      final state = _newState(api);
      final src = _sourceFile(
        Directory(FamilyChatMediaStore.root.path),
        'e.jpg',
        utf8.encode('fake-jpeg-bytes-delete-local-0123456789'),
      );
      final media = await _stage(state, src);

      await state.postFamilyMessage(
        '要删掉的图',
        localMediaPath: media.localPath,
        attachmentId: media.attachmentId,
        mediaMime: media.mime,
      );
      final id = state.messages.single['id'].toString();
      expect(File(media.localPath).existsSync(), isTrue);
      expect(api.stored, isEmpty);

      await state.deleteLocalFamilyMessage(id);
      expect(state.messages, isEmpty);
      expect(await _rawQueue(state), isEmpty);
      expect(File(media.localPath).existsSync(), isFalse, reason: '私有目录里的本机引用一并清理');
      expect(src.existsSync(), isTrue, reason: '相册源文件不受影响');
      expect(api.puts, isEmpty);
      expect(api.stored, isEmpty);
    });
  });

  group('v1.7 C3 图片预览确认层（Widget）', () {
    testWidgets('展示已暂存图片与说明输入框；取消返回 null（清理暂存、不产生待发），确认才返回说明并正式入队', (tester) async {
      final root = _freshRoot();
      final api = _FakeMediaApi();
      late AppState state;
      late FamilyChatStagedMedia stagedCancel;
      late FamilyChatStagedMedia stagedConfirm;
      await tester.runAsync(() async {
        await api.start();
        SharedPreferences.setMockInitialValues({});
        state = _newState(api);
        final src = _sourceFile(root, 'album.png', _pngBytes);
        stagedCancel = await _stage(state, src);
        stagedConfirm = await _stage(state, src);
      });
      addTearDown(() async {
        await tester.runAsync(api.close);
      });

      String? lastResult;
      var opened = 0;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  opened++;
                  lastResult = await showFamilyChatMediaPreview(
                    context: context,
                    staged: opened == 1 ? stagedCancel : stagedConfirm,
                    initialCaption: opened == 1 ? '原说明' : '',
                  );
                },
                child: const Text('open-preview'),
              ),
            ),
          ),
        ),
      ));

      // ---- 第一次：取消 ----
      await tester.tap(find.text('open-preview'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('发送图片前确认'), findsOneWidget);
      final previewImage = tester.widget<Image>(
        find.byKey(const ValueKey('family-chat-media-preview-image')),
      );
      expect(previewImage.image, isA<FileImage>());
      expect((previewImage.image as FileImage).file.path, stagedCancel.localPath,
          reason: '预览的是已复制到私有目录的暂存文件');
      final captionField = tester.widget<TextField>(
        find.byKey(const ValueKey('family-chat-media-caption')),
      );
      expect(captionField.controller!.text, '原说明', reason: '输入框草稿带入说明');
      expect(find.byKey(const ValueKey('family-chat-media-cancel')), findsOneWidget);
      expect(find.byKey(const ValueKey('family-chat-media-confirm')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('family-chat-media-cancel')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(lastResult, isNull, reason: '取消返回 null');
      expect(find.text('发送图片前确认'), findsNothing);
      // 页面在取消分支只做清理：不调用 postFamilyMessage → 不产生待发。
      await tester.runAsync(() async {
        await FamilyChatMediaStore.discard(stagedCancel.localPath);
        expect(File(stagedCancel.localPath).existsSync(), isFalse,
            reason: '取消后暂存文件被清理');
        expect(state.messages, isEmpty, reason: '取消不产生待发行');
        expect(await _rawQueue(state), isEmpty, reason: '取消不写队列持久化');
        expect(api.uploads, isEmpty);
        expect(api.puts, isEmpty);
      });

      // ---- 第二次：填写说明并确认 ----
      await tester.tap(find.text('open-preview'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('发送图片前确认'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('family-chat-media-caption')),
        '  周末公园  ',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('family-chat-media-confirm')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(lastResult, '周末公园', reason: '确认返回去掉首尾空白后的图片说明');
      expect(find.text('发送图片前确认'), findsNothing);
      expect(File(stagedConfirm.localPath).existsSync(), isTrue,
          reason: '确认后保留暂存文件作为待发消息的本机引用');

      // 确认分支才正式入队：同一暂存文件/附件 ID，说明作为消息内容与图片一起提交。
      await tester.runAsync(() async {
        expect(state.messages, isEmpty, reason: '点发送前仍未入队');
        await state.postFamilyMessage(
          lastResult!,
          localMediaPath: stagedConfirm.localPath,
          attachmentId: stagedConfirm.attachmentId,
          mediaMime: stagedConfirm.mime,
          mediaWidth: stagedConfirm.width,
          mediaHeight: stagedConfirm.height,
        );
        expect(api.uploads.length, 1);
        expect(api.puts.length, 1);
        expect(api.puts.single['content'], '周末公园');
        expect(api.puts.single['image_url'], '/api/uploads/up_1.png');
        expect(api.stored.length, 1);
        final row = state.messages.single;
        expect(row['id'], api.puts.single['id']);
        expect(row['_local_pending'], isNot(true));
        expect(row['image_url'], '/api/uploads/up_1.png');
        expect(row['content'], '周末公园');
        expect(row['owner_id'], 'mem1');
        expect(await _rawQueue(state), isEmpty);
      });
    });
  });
}
