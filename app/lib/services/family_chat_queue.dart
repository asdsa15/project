import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// 家庭聊天本机待发队列的状态（v1.7 C3）。
class FamilyChatStatus {
  static const String pending = 'pending'; // 本地待发
  static const String uploading = 'uploading'; // 上传中
  static const String unknown = 'unknown'; // 结果不明（正在核对）
  static const String failed = 'failed'; // 发送失败，可重试
  static const String sent = 'sent'; // 已发送（不落盘，仅作语义值）

  static String label(String status) {
    switch (status) {
      case uploading:
        return '上传中';
      case unknown:
        return '结果不明';
      case failed:
        return '发送失败';
      case sent:
        return '已发送';
      case pending:
      default:
        return '本地待发';
    }
  }
}

/// 一条本机持久化的待发/在途消息。写入 SharedPreferences 后再发起网络请求，
/// 进程被杀或断网后可恢复。
///
/// 图片消息（v1.7 C3 媒体可靠发送）在同一记录上追加：
/// - [localMediaPath]：选图后先压缩并复制到应用私有媒体目录的本机引用；
/// - [attachmentId]：客户端生成的附件标识（同一附件重试复用，不重新生成）；
/// - [imageUrl] / [remoteFilename]：附件上传成功后拿到的文件 URL / 文件名，
///   一拿到就落盘；之后（消息提交失败、结果不明、杀进程恢复）都只补消息提交，
///   不会重复上传。
class FamilyChatPending {
  final String id;
  final String content;
  final String? imageUrl;
  final bool pinned;
  final String createdAtLocal;
  final String status;
  final int attempt;
  final int uploadAttempt;
  final String? lastError;
  final String conversation;
  final String memberId;
  final String instanceId;
  final String? localMediaPath;
  final String? attachmentId;
  final String? mediaMime;
  final int? mediaWidth;
  final int? mediaHeight;
  final String? remoteFilename;
  /// v1.9 C4：引用回复的原消息 ID（随消息提交为 reply_to_id）。
  final String? replyToId;
  /// v1.9 C4：@提及 的成员 ID 列表（随消息提交为 mentions）。
  final List<String> mentions;
  /// v1.9 O3：是否「不可自动补发」的失败（服务端明确 4xx 拒绝 / 本机图片丢失）。
  /// 这类失败需要用户手动重试或重新选图；其余 failed/unknown 在回到前台/刷新后会由
  /// [flushPendingChatMessages] 自动用同一 ID 补发，避免长期停留在本地待发。
  final bool rejected;

  const FamilyChatPending({
    required this.id,
    required this.content,
    this.imageUrl,
    this.pinned = false,
    required this.createdAtLocal,
    this.status = FamilyChatStatus.pending,
    this.attempt = 0,
    this.uploadAttempt = 0,
    this.lastError,
    this.conversation = FamilyChatQueue.conversationId,
    required this.memberId,
    required this.instanceId,
    this.localMediaPath,
    this.attachmentId,
    this.mediaMime,
    this.mediaWidth,
    this.mediaHeight,
    this.remoteFilename,
    this.replyToId,
    this.mentions = const <String>[],
    this.rejected = false,
  });

  /// 是否有本机持久化的图片引用（待发阶段用它先展示本地图）。
  bool get hasLocalMedia =>
      localMediaPath != null && localMediaPath!.isNotEmpty;

  /// 是否有远端图片地址（上传成功或调用方直接传入的远端 URL）。
  bool get hasRemoteImage => imageUrl != null && imageUrl!.isNotEmpty;

  /// 是否图片消息（本地图或远端图）。
  bool get isImage => hasLocalMedia || hasRemoteImage;

  /// 进入发送流程时是否还需要先上传附件：有本地图但还没有远端 URL。
  bool get needsMediaUpload => hasLocalMedia && !hasRemoteImage;

  /// 图片宽高比（无尺寸信息时为 null，由 UI 用默认占位比例）。
  double? get mediaAspectRatio {
    final w = mediaWidth;
    final h = mediaHeight;
    if (w == null || h == null || w <= 0 || h <= 0) return null;
    return w / h;
  }

  FamilyChatPending copyWith({
    String? content,
    String? imageUrl,
    bool clearImageUrl = false,
    bool? pinned,
    String? status,
    int? attempt,
    int? uploadAttempt,
    String? lastError,
    bool clearLastError = false,
    String? localMediaPath,
    String? attachmentId,
    String? mediaMime,
    int? mediaWidth,
    int? mediaHeight,
    String? remoteFilename,
    String? replyToId,
    bool clearReplyToId = false,
    List<String>? mentions,
    bool? rejected,
  }) {
    return FamilyChatPending(
      id: id,
      content: content ?? this.content,
      imageUrl: clearImageUrl ? null : (imageUrl ?? this.imageUrl),
      pinned: pinned ?? this.pinned,
      createdAtLocal: createdAtLocal,
      status: status ?? this.status,
      attempt: attempt ?? this.attempt,
      uploadAttempt: uploadAttempt ?? this.uploadAttempt,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
      conversation: conversation,
      memberId: memberId,
      instanceId: instanceId,
      localMediaPath: localMediaPath ?? this.localMediaPath,
      attachmentId: attachmentId ?? this.attachmentId,
      mediaMime: mediaMime ?? this.mediaMime,
      mediaWidth: mediaWidth ?? this.mediaWidth,
      mediaHeight: mediaHeight ?? this.mediaHeight,
      remoteFilename: remoteFilename ?? this.remoteFilename,
      replyToId: clearReplyToId ? null : (replyToId ?? this.replyToId),
      mentions: mentions ?? this.mentions,
      rejected: rejected ?? this.rejected,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'content': content,
        'imageUrl': imageUrl,
        'pinned': pinned,
        'createdAtLocal': createdAtLocal,
        'status': status,
        'attempt': attempt,
        'uploadAttempt': uploadAttempt,
        'lastError': lastError,
        'conversation': conversation,
        'memberId': memberId,
        'instanceId': instanceId,
        'localMediaPath': localMediaPath,
        'attachmentId': attachmentId,
        'mediaMime': mediaMime,
        'mediaWidth': mediaWidth,
        'mediaHeight': mediaHeight,
        'remoteFilename': remoteFilename,
        'replyToId': replyToId,
        'mentions': mentions,
        'rejected': rejected,
      };

  static String? _optStr(dynamic v) {
    if (v == null) return null;
    final s = v.toString();
    return s.isEmpty ? null : s;
  }

  static int? _optInt(dynamic v) {
    if (v == null) return null;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString());
  }

  static FamilyChatPending? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final map = raw.map((k, v) => MapEntry(k.toString(), v));
    final id = map['id']?.toString();
    if (id == null || id.isEmpty) return null;
    final createdAt = map['createdAtLocal']?.toString() ??
        map['created_at']?.toString() ??
        DateTime.now().toUtc().toIso8601String();
    final image = _optStr(map['imageUrl']) ?? _optStr(map['image_url']);
    final attempt = map['attempt'];
    final uploadAttempt = map['uploadAttempt'] ?? map['upload_attempt'];
    final pinnedRaw = map['pinned'] ?? map['is_pinned'];
    return FamilyChatPending(
      id: id,
      content: map['content']?.toString() ?? '',
      imageUrl: image,
      pinned: pinnedRaw == true || pinnedRaw == 1 || pinnedRaw == '1',
      createdAtLocal: createdAt,
      status: map['status']?.toString() ?? FamilyChatStatus.pending,
      attempt: attempt is num ? attempt.toInt() : int.tryParse('$attempt') ?? 0,
      uploadAttempt: uploadAttempt is num
          ? uploadAttempt.toInt()
          : int.tryParse('$uploadAttempt') ?? 0,
      lastError: _optStr(map['lastError']),
      conversation:
          map['conversation']?.toString() ?? FamilyChatQueue.conversationId,
      memberId: map['memberId']?.toString() ?? '',
      instanceId: map['instanceId']?.toString() ?? '',
      localMediaPath: _optStr(map['localMediaPath']) ??
          _optStr(map['local_media_path']),
      attachmentId:
          _optStr(map['attachmentId']) ?? _optStr(map['attachment_id']),
      mediaMime: _optStr(map['mediaMime']) ?? _optStr(map['media_mime']),
      mediaWidth:
          _optInt(map['mediaWidth']) ?? _optInt(map['media_width']),
      mediaHeight:
          _optInt(map['mediaHeight']) ?? _optInt(map['media_height']),
      remoteFilename: _optStr(map['remoteFilename']) ??
          _optStr(map['remote_filename']),
      replyToId: _optStr(map['replyToId']) ?? _optStr(map['reply_to_id']),
      mentions: _optStringList(map['mentions'] ?? map['mentions_json']),
      rejected: map['rejected'] == true ||
          map['rejected'] == 1 ||
          map['rejected'] == '1',
    );
  }

  static List<String> _optStringList(dynamic raw) {
    if (raw == null) return const <String>[];
    dynamic decoded = raw;
    if (raw is String) {
      if (raw.trim().isEmpty) return const <String>[];
      try {
        decoded = jsonDecode(raw);
      } catch (_) {
        return const <String>[];
      }
    }
    if (decoded is! List) return const <String>[];
    final out = <String>[];
    for (final item in decoded) {
      final s = item?.toString().trim() ?? '';
      if (s.isNotEmpty && !out.contains(s)) out.add(s);
    }
    return List<String>.unmodifiable(out);
  }
}

/// 家庭聊天待发队列（按 实例ID + 成员ID + 会话 隔离）。
class FamilyChatQueue {
  static const String conversationId = 'family';
  static const String _prefix = 'family_chat_queue_v1_';
  static const String _draftPrefix = 'family_chat_draft_v1_';

  final String instanceId;
  final String memberId;
  final String conversation;
  final String scopeKey;
  final List<FamilyChatPending> entries;

  FamilyChatQueue._(
    this.instanceId,
    this.memberId,
    this.conversation,
    this.scopeKey,
    this.entries,
  );

  /// 实例 ID：归一化后的服务端地址（去尾斜杠、小写）。
  static String normalizeInstance(String url) {
    var u = url.trim();
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    return u.toLowerCase();
  }

  static String scopeOf(
    String instanceId,
    String memberId, [
    String conversation = conversationId,
  ]) {
    return '${normalizeInstance(instanceId)}|$memberId|$conversation';
  }

  static String storageKeyFor(
    String instanceId,
    String memberId, [
    String conversation = conversationId,
  ]) {
    final encoded = base64Url
        .encode(utf8.encode(scopeOf(instanceId, memberId, conversation)))
        .replaceAll('=', '');
    return '$_prefix$encoded';
  }

  static String draftKeyFor(
    String instanceId,
    String memberId, [
    String conversation = conversationId,
  ]) {
    final encoded = base64Url
        .encode(utf8.encode(scopeOf(instanceId, memberId, conversation)))
        .replaceAll('=', '');
    return '$_draftPrefix$encoded';
  }

  static Future<FamilyChatQueue> load(
    String instanceId,
    String memberId, {
    String conversation = conversationId,
  }) async {
    final normalized = normalizeInstance(instanceId);
    final key = storageKeyFor(normalized, memberId, conversation);
    final entries = <FamilyChatPending>[];
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(key);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final seen = <String>{};
          for (final item in decoded) {
            var entry = FamilyChatPending.fromJson(item);
            if (entry == null || !seen.add(entry.id)) continue;
            // 进程重启后不会再有“上传中”的在途请求：归一为本地待发，
            // 打开聊天页时由 flushPendingChatMessages 以同一 ID 重发。
            if (entry.status == FamilyChatStatus.uploading) {
              entry = entry.copyWith(status: FamilyChatStatus.pending);
            }
            // “已发送”不落盘；若历史遗留则直接丢弃。
            if (entry.status == FamilyChatStatus.sent) continue;
            entries.add(entry);
          }
        }
      }
    } catch (_) {
      // 损坏的队列不阻塞聊天；保留空队列。
    }
    return FamilyChatQueue._(normalized, memberId, conversation, key, entries);
  }

  FamilyChatPending? byId(String id) {
    for (final e in entries) {
      if (e.id == id) return e;
    }
    return null;
  }

  Future<void> persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      scopeKey,
      jsonEncode(entries.map((e) => e.toJson()).toList()),
    );
  }

  /// 新增或按 id 替换一条记录，先落盘成功再返回。
  Future<void> put(FamilyChatPending entry) async {
    final idx = entries.indexWhere((e) => e.id == entry.id);
    if (idx >= 0) {
      entries[idx] = entry;
    } else {
      entries.add(entry);
    }
    await persist();
  }

  Future<void> remove(String id) async {
    final before = entries.length;
    entries.removeWhere((e) => e.id == id);
    if (entries.length != before) {
      await persist();
    }
  }

  Future<void> clear() async {
    entries.clear();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(scopeKey);
  }

  // ---- 草稿（同样按 实例+成员 隔离；发送成功前保留，失败恢复） ----

  static Future<String> loadDraft({
    required String instanceId,
    required String memberId,
    String conversation = conversationId,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(draftKeyFor(instanceId, memberId, conversation)) ??
          '';
    } catch (_) {
      return '';
    }
  }

  static Future<void> saveDraft({
    required String instanceId,
    required String memberId,
    required String text,
    String conversation = conversationId,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = draftKeyFor(instanceId, memberId, conversation);
      if (text.trim().isEmpty) {
        await prefs.remove(key);
      } else {
        await prefs.setString(key, text);
      }
    } catch (_) {
      // 草稿只是附加保护，写失败不打断输入。
    }
  }

  static Future<void> clearDraft({
    required String instanceId,
    required String memberId,
    String conversation = conversationId,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(draftKeyFor(instanceId, memberId, conversation));
    } catch (_) {}
  }
}

/// 已压缩并复制到应用私有目录、等待用户在预览确认层确认的图片。
/// 确认发送前不进入待发队列、不产生消息记录；取消时删除该暂存文件。
class FamilyChatStagedMedia {
  final String attachmentId;
  final String localPath;
  final String mime;
  final int? width;
  final int? height;
  final int bytes;

  const FamilyChatStagedMedia({
    required this.attachmentId,
    required this.localPath,
    required this.mime,
    this.width,
    this.height,
    required this.bytes,
  });

  double? get aspectRatio {
    final w = width;
    final h = height;
    if (w == null || h == null || w <= 0 || h <= 0) return null;
    return w / h;
  }
}

/// 聊天图片的本机持久引用存储（v1.7 C3）。
///
/// 不能新增依赖（pubspec 无 path_provider），默认根目录取
/// `<Directory.systemTemp>/lifeos_chat_media`：在 Android 上是应用私有 cache 目录、
/// iOS 为沙盒 tmp、桌面为当前用户临时目录，均不依赖外部存储权限；每次落盘后
/// `flush: true`。测试可通过 [rootOverride] 注入临时目录。
///
/// 目录按 `实例 / 成员` 隔离：`<root>/<b64(instance)>/<b64(member)>/<attachmentId>.<ext>`，
/// 队列记录里保存 [FamilyChatStagedMedia.localPath] 这个绝对路径作为可恢复引用。
class FamilyChatMediaStore {
  static const String _dirName = 'lifeos_chat_media';
  static const Uuid _uuid = Uuid();
  static Directory? _rootOverride;

  /// 测试注入用；传 null 恢复默认根目录。
  static set rootOverride(Directory? dir) => _rootOverride = dir;
  static Directory? get rootOverride => _rootOverride;

  static String get _sep => Platform.pathSeparator;

  static Directory get root {
    final o = _rootOverride;
    if (o != null) return o;
    return Directory('${Directory.systemTemp.path}$_sep$_dirName');
  }

  /// 把任意字符串编码成安全的单层目录名。
  static String _safeName(String raw) =>
      base64Url.encode(utf8.encode(raw)).replaceAll('=', '');

  /// 某 实例+成员 的媒体目录（不自动创建）。
  static Directory memberDir({
    required String instanceId,
    required String memberId,
  }) {
    final i = _safeName(FamilyChatQueue.normalizeInstance(instanceId));
    final m = _safeName(memberId);
    return Directory('${root.path}$_sep$i$_sep$m');
  }

  /// 根据扩展名/MIME 归一化为服务端 `/api/uploads` 接受的三种类型之一。
  static String normalizeMime(String? mime, {String? pathHint}) {
    String? fromExt(String? p) {
      if (p == null || p.isEmpty) return null;
      final lower = p.toLowerCase();
      if (lower.endsWith('.png')) return 'image/png';
      if (lower.endsWith('.webp')) return 'image/webp';
      if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
        return 'image/jpeg';
      }
      return null;
    }

    final m = (mime ?? '').trim().toLowerCase();
    if (m == 'image/png') return 'image/png';
    if (m == 'image/webp') return 'image/webp';
    if (m == 'image/jpeg' || m == 'image/jpg') return 'image/jpeg';
    return fromExt(pathHint) ?? 'image/jpeg';
  }

  static String extForMime(String mime) {
    switch (mime) {
      case 'image/png':
        return 'png';
      case 'image/webp':
        return 'webp';
      default:
        return 'jpg';
    }
  }

  /// 读取图片宽高（提前保留气泡显示比例）；解码失败返回 null，不阻塞发送。
  static Future<({int width, int height})?> readImageSize(String path) async {
    try {
      final bytes = await File(path).readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      try {
        final frame = await codec.getNextFrame();
        final image = frame.image;
        final size = (width: image.width, height: image.height);
        image.dispose();
        return size;
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return null;
    }
  }

  /// 把选图/拍照得到的文件复制进应用私有媒体目录，得到可恢复的本机引用。
  /// [sourcePath] 可能是系统相册/相机的临时文件，落盘后即使临时文件被清理、
  /// 进程被杀，仍可从返回的 [FamilyChatStagedMedia.localPath] 恢复展示与重传。
  static Future<FamilyChatStagedMedia> stage({
    required String sourcePath,
    required String instanceId,
    required String memberId,
    String? mime,
    String? fileNameHint,
    String? attachmentId,
  }) async {
    final dir = memberDir(instanceId: instanceId, memberId: memberId);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final bytes = await File(sourcePath).readAsBytes();
    final resolvedMime = normalizeMime(
      mime,
      pathHint: fileNameHint != null && fileNameHint.isNotEmpty
          ? fileNameHint
          : sourcePath,
    );
    final attId = (attachmentId == null || attachmentId.isEmpty)
        ? _uuid.v4()
        : attachmentId;
    final target = File(
      '${dir.path}$_sep$attId.${extForMime(resolvedMime)}',
    );
    await target.writeAsBytes(bytes, flush: true);
    final size = await readImageSize(target.path);
    return FamilyChatStagedMedia(
      attachmentId: attId,
      localPath: target.path,
      mime: resolvedMime,
      width: size?.width,
      height: size?.height,
      bytes: bytes.length,
    );
  }

  /// 路径是否位于本应用管理的媒体根目录内（删除前的保护判断）。
  static bool isManaged(String path) {
    try {
      final rootPath = root.absolute.path;
      final p = File(path).absolute.path;
      final prefix = rootPath.endsWith(_sep) ? rootPath : '$rootPath$_sep';
      return p.startsWith(prefix);
    } catch (_) {
      return false;
    }
  }

  /// 删除一个本应用管理的媒体文件（取消预览、删除本地待发/失败项时清理）。
  /// 非托管路径一律忽略，避免误删相册原图。
  static Future<void> discard(String? localPath) async {
    if (localPath == null || localPath.isEmpty) return;
    if (!isManaged(localPath)) return;
    try {
      final f = File(localPath);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  static Future<bool> exists(String? localPath) async {
    if (localPath == null || localPath.isEmpty) return false;
    try {
      return await File(localPath).exists();
    } catch (_) {
      return false;
    }
  }
}
