// 路线 D · 音乐与阅读外部源客户端（对接服务端 /api/leisure/*）。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'ai_boundary_guard.dart';
import 'api_client.dart';
import 'vision_preprocess_service.dart';

class LeisureRemoteTrack {
  const LeisureRemoteTrack({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationSec,
    required this.streamUrl,
    required this.provider,
    this.isLive = false,
    this.coverUrl = '',
  });

  final String id;
  final String title;
  final String artist;
  final String album;
  final int durationSec;
  final String streamUrl;
  final String provider;
  final bool isLive;
  final String coverUrl;

  factory LeisureRemoteTrack.fromJson(Map<String, dynamic> m) {
    return LeisureRemoteTrack(
      id: (m['id'] ?? '').toString(),
      title: (m['title'] ?? '未命名曲目').toString(),
      artist: (m['artist'] ?? '').toString(),
      album: (m['album'] ?? '').toString(),
      durationSec: (m['duration_sec'] as num?)?.toInt() ?? 0,
      streamUrl: (m['stream_url'] ?? '').toString(),
      provider: (m['provider'] ?? '').toString(),
      isLive: m['is_live'] == true,
      coverUrl: (m['cover_url'] ?? m['cover'] ?? '').toString(),
    );
  }
}

/// 歌单导入匹配预览的详细结果（含「已匹配 / 待手动替换 / 重复跳过」统计）。
class PlaylistImportDetail {
  const PlaylistImportDetail({
    required this.tracks,
    required this.total,
    required this.matchedCount,
    required this.unmatchedCount,
    required this.duplicateCount,
    required this.source,
    required this.platform,
    this.duplicates = const <({String title, String artist})>[],
    this.playlistName = '',
    this.warnings = const <String>[],
  });

  final List<({String title, String artist, LeisureRemoteTrack? matched})>
  tracks;
  final int total;
  final int matchedCount;
  final int unmatchedCount;
  final int duplicateCount;
  final String source;
  final String platform;
  final List<({String title, String artist})> duplicates;
  final String playlistName;
  final List<String> warnings;
}

class MusicChartGroup {
  const MusicChartGroup({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.items,
  });

  final String id;
  final String title;
  final String subtitle;
  final List<LeisureRemoteTrack> items;
}

class LeisureRemoteBook {
  const LeisureRemoteBook({
    required this.id,
    required this.title,
    required this.author,
    required this.summary,
    required this.textUrl,
    required this.format,
    required this.provider,
  });

  final String id;
  final String title;
  final String author;
  final String summary;
  final String textUrl;
  final String format;
  final String provider;

  factory LeisureRemoteBook.fromJson(Map<String, dynamic> m) {
    return LeisureRemoteBook(
      id: (m['id'] ?? '').toString(),
      title: (m['title'] ?? '未命名书籍').toString(),
      author: (m['author'] ?? '未知作者').toString(),
      summary: (m['summary'] ?? '').toString(),
      textUrl: (m['text_url'] ?? '').toString(),
      format: (m['format'] ?? 'txt').toString(),
      provider: (m['provider'] ?? '').toString(),
    );
  }
}

class KugouStatus {
  const KugouStatus({
    required this.configured,
    required this.loggedIn,
    required this.authExpired,
    required this.nickname,
    required this.vipType,
    required this.shareStreamWithFamily,
    required this.usingSharedStream,
    this.sharedFromNickname,
  });

  final bool configured;
  final bool loggedIn;
  final bool authExpired;
  final String nickname;
  final int vipType;
  final bool shareStreamWithFamily;
  final bool usingSharedStream;
  final String? sharedFromNickname;

  factory KugouStatus.fromJson(Map<String, dynamic> m) => KugouStatus(
    configured: m['configured'] == true,
    loggedIn: m['logged_in'] == true,
    authExpired: m['auth_expired'] == true,
    nickname: (m['nickname'] ?? '').toString(),
    vipType: (m['vip_type'] as num?)?.toInt() ?? 0,
    shareStreamWithFamily: m['share_stream_with_family'] == true,
    usingSharedStream: m['using_shared_stream'] == true,
    sharedFromNickname: m['shared_from_nickname']?.toString(),
  );
}

class KugouPlaylist {
  const KugouPlaylist({
    required this.id,
    required this.name,
    required this.count,
    required this.pic,
    required this.isLiked,
  });

  final String id;
  final String name;
  final int count;
  final String pic;
  final bool isLiked;

  factory KugouPlaylist.fromJson(Map<String, dynamic> m) => KugouPlaylist(
    id: (m['id'] ?? '').toString(),
    name: (m['name'] ?? '未命名歌单').toString(),
    count: (m['count'] as num?)?.toInt() ?? 0,
    pic: (m['pic'] ?? '').toString(),
    isLiked: m['is_liked'] == true,
  );
}

class LeisureSearchResult<T> {
  const LeisureSearchResult({
    required this.provider,
    required this.label,
    required this.hint,
    required this.items,
    this.page = 1,
    this.total = 0,
    this.hasMore = false,
  });

  final String provider;
  final String label;
  final String hint;
  final List<T> items;
  final int page;
  final int total;
  final bool hasMore;
}

class LeisureRemoteService {
  LeisureRemoteService(
    this.apiClient, {
    http.Client? httpClient,
    VisionPreprocessService? visionPreprocess,
  }) : _http = httpClient ?? http.Client(),
       _preprocess = visionPreprocess ?? VisionPreprocessService();

  final LifeOsApiClient apiClient;
  final http.Client _http;
  final VisionPreprocessService _preprocess;

  String get serverOrigin {
    final base = apiClient.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    return base;
  }

  Map<String, String> get authHeaders {
    final key = apiClient.apiKey.trim();
    return {
      'Accept': 'application/json',
      if (key.isNotEmpty) 'X-Api-Key': key,
      if (key.isNotEmpty) 'Authorization': 'Bearer $key',
    };
  }

  /// 将服务端返回的相对流路径（如 `/api/leisure/music/stream/123`）解析为完整可播 URL。
  String resolveStreamUrl(String raw) {
    final s = raw.trim();
    if (s.startsWith('http://') || s.startsWith('https://')) return s;
    if (s.startsWith('/')) return '$serverOrigin$s';
    return '$serverOrigin/$s';
  }

  Future<Map<String, dynamic>> _getJson(String pathAndQuery) async {
    final origin = serverOrigin;
    if (origin.isEmpty) {
      throw Exception('尚未配置服务器地址');
    }
    final uri = Uri.parse('$origin$pathAndQuery');
    final res = await _http
        .get(uri, headers: authHeaders)
        .timeout(const Duration(seconds: 20));
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = decoded is Map
          ? (decoded['message'] ?? decoded['error'] ?? '请求失败').toString()
          : 'HTTP ${res.statusCode}';
      throw Exception(msg);
    }
    return decoded is Map
        ? Map<String, dynamic>.from(decoded)
        : <String, dynamic>{};
  }

  Future<LeisureSearchResult<LeisureRemoteTrack>> searchMusic(
    String query, {
    int page = 1,
    int limit = 30,
  }) async {
    final q = Uri.encodeQueryComponent(query.trim());
    final data = await _getJson(
      '/api/leisure/music/search?q=$q&page=$page&limit=$limit',
    );
    final status = data['status'] is Map
        ? Map<String, dynamic>.from(data['status'] as Map)
        : const <String, dynamic>{};
    final rawItems = data['items'] is List ? data['items'] as List : const [];
    final items = rawItems
        .whereType<Map>()
        .map((m) => LeisureRemoteTrack.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    return LeisureSearchResult<LeisureRemoteTrack>(
      provider: (data['provider'] ?? status['provider'] ?? '').toString(),
      label: (status['label'] ?? '在线音源').toString(),
      hint: (status['hint'] ?? '').toString(),
      items: items,
      page: (data['page'] as num?)?.toInt() ?? page,
      total: (data['total'] as num?)?.toInt() ?? items.length,
      hasMore: data['has_more'] == true,
    );
  }

  Future<({String? b64, String? mime})> _preparePlaylistImage(
    String? imageBase64,
    String? imageMime,
  ) async {
    var outboundImageB64 = imageBase64?.trim();
    var outboundImageMime = imageMime?.trim();
    if (outboundImageB64 != null && outboundImageB64.isNotEmpty) {
      final plain = outboundImageB64.replaceFirst(
        RegExp(r'^data:image/[a-zA-Z0-9+.-]+;base64,'),
        '',
      );
      final Uint8List bytes;
      try {
        bytes = base64Decode(plain);
      } on FormatException {
        throw Exception('图片内容无法解析，不会上传云端模型。请换一张图片或改用文字粘贴歌单。');
      }
      if (bytes.isEmpty) {
        throw Exception('未读取到图片内容，不会上传云端模型。请换一张图片或改用文字粘贴歌单。');
      }
      final precheck = await precheckClientImageForCloud(
        _preprocess,
        bytes,
        name: 'playlist',
        mimeType: outboundImageMime,
      );
      if (!precheck.allowed) {
        throw Exception(precheck.reason ?? '图片未通过本机安全预检，不会上传云端模型。请改用文字粘贴歌单。');
      }
      final upload = precheck.preprocess!;
      outboundImageB64 = base64Encode(upload.bytes);
      outboundImageMime = upload.mimeType;
    }
    return (b64: outboundImageB64, mime: outboundImageMime);
  }

  PlaylistImportDetail _parseImportDetail(Map<String, dynamic> decoded) {
    final tracks = (decoded['tracks'] is List)
        ? decoded['tracks'] as List
        : const [];
    final list = tracks
        .whereType<Map>()
        .map((raw) {
          final m = Map<String, dynamic>.from(raw);
          final matchedRaw = m['matched'];
          final matched = matchedRaw is Map
              ? LeisureRemoteTrack.fromJson(
                  Map<String, dynamic>.from(matchedRaw),
                )
              : null;
          return (
            title: (m['title'] ?? '').toString().trim(),
            artist: (m['artist'] ?? '').toString().trim(),
            matched: matched,
          );
        })
        .where((e) => e.title.isNotEmpty)
        .toList();
    final summary = decoded['summary'] is Map
        ? Map<String, dynamic>.from(decoded['summary'] as Map)
        : const <String, dynamic>{};
    final matchedCount =
        (summary['matched_count'] as num?)?.toInt() ??
        list.where((e) => e.matched != null).length;
    return PlaylistImportDetail(
      tracks: list,
      total: (summary['total'] as num?)?.toInt() ?? list.length,
      matchedCount: matchedCount,
      unmatchedCount:
          (summary['unmatched_count'] as num?)?.toInt() ??
          (list.length - matchedCount),
      duplicateCount: (summary['duplicate_count'] as num?)?.toInt() ?? 0,
      source: (decoded['source'] ?? 'text').toString(),
      platform: (decoded['platform'] ?? summary['platform'] ?? '').toString(),
      playlistName: (summary['playlist_name'] ?? '').toString(),
      warnings:
          (decoded['warnings'] is List ? decoded['warnings'] as List : const [])
              .map((e) => e.toString())
              .where((e) => e.trim().isNotEmpty)
              .toList(growable: false),
    );
  }

  Map<String, dynamic> _importBody({
    String? text,
    String? imageBase64,
    String? imageMime,
    int? matchLimit,
  }) {
    return {
      if (text != null && text.trim().isNotEmpty) 'text': text.trim(),
      if (imageBase64 != null && imageBase64.isNotEmpty)
        'image_base64': imageBase64,
      if (imageMime != null && imageMime.isNotEmpty) 'image_mime': imageMime,
      if (matchLimit != null) 'match_limit': matchLimit,
    };
  }

  /// 完整导入预览（链接直导 / 纯文本 / 截图识别）：无 20/40 截断，带重复跳过与匹配汇总。
  Future<PlaylistImportDetail> importPlaylistDetail({
    String? text,
    String? imageBase64,
    String? imageMime,
    int matchLimit = 500,
  }) async {
    final origin = serverOrigin;
    if (origin.isEmpty) throw Exception('尚未配置服务器地址');
    final prepared = await _preparePlaylistImage(imageBase64, imageMime);
    final uri = Uri.parse('$origin/api/leisure/music/import-playlist');
    final res = await _http
        .post(
          uri,
          headers: {...authHeaders, 'Content-Type': 'application/json'},
          body: jsonEncode(
            _importBody(
              text: text,
              imageBase64: prepared.b64,
              imageMime: prepared.mime,
              matchLimit: matchLimit,
            ),
          ),
        )
        .timeout(const Duration(seconds: 180));
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = decoded is Map
          ? (decoded['message'] ?? decoded['error'] ?? '导入失败').toString()
          : 'HTTP ${res.statusCode}';
      throw Exception(msg);
    }
    return _parseImportDetail(Map<String, dynamic>.from(decoded as Map));
  }

  /// v2.5.2 兼容旧签名接口。
  Future<List<({String title, String artist, LeisureRemoteTrack? matched})>>
  importPlaylist({String? text, String? imageBase64, String? imageMime}) async {
    final detail = await importPlaylistDetail(
      text: text,
      imageBase64: imageBase64,
      imageMime: imageMime,
    );
    return detail.tracks;
  }

  /// 限流队列异步导入 + 进度轮询（服务端旧版不支持任务接口时自动回退同步接口）。
  Future<PlaylistImportDetail> importPlaylistWithProgress({
    String? text,
    String? imageBase64,
    String? imageMime,
    void Function(int processed, int total)? onProgress,
  }) async {
    if (originOrEmpty.isEmpty) throw Exception('尚未配置服务器地址');
    final prepared = await _preparePlaylistImage(imageBase64, imageMime);
    try {
      final created = await _sendJson(
        'POST',
        '/api/leisure/music/import-playlist/jobs',
        body: _importBody(
          text: text,
          imageBase64: prepared.b64,
          imageMime: prepared.mime,
          matchLimit: 500,
        ),
      );
      final jobId = (created['job_id'] ?? '').toString();
      if (jobId.isEmpty) throw StateError('missing job_id');
      final deadline = DateTime.now().add(const Duration(minutes: 6));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 800));
        final st = await _getJson(
          '/api/leisure/music/import-playlist/jobs/${Uri.encodeComponent(jobId)}',
        );
        final status = (st['status'] ?? '').toString();
        onProgress?.call(
          (st['processed'] as num?)?.toInt() ?? 0,
          (st['total'] as num?)?.toInt() ?? 0,
        );
        if (status == 'done') {
          final result = st['result'];
          if (result is Map)
            return _parseImportDetail(Map<String, dynamic>.from(result));
          throw Exception('导入任务完成但返回为空');
        }
        if (status == 'error') {
          throw Exception((st['error'] ?? '歌单导入失败').toString());
        }
      }
      throw Exception('歌单匹配超时，请稍后重试或减少单次曲目数量');
    } on Exception catch (e) {
      final msg = e.toString();
      // 服务端尚未提供任务接口（404）或网络不支持长轮询时回退同步接口；业务解析错误不盲目重试
      if (msg.contains('404') ||
          msg.contains('Not Found') ||
          msg.contains('not found')) {
        return importPlaylistDetail(
          text: text,
          imageBase64: prepared.b64,
          imageMime: prepared.mime,
        );
      }
      rethrow;
    }
  }

  String get originOrEmpty => serverOrigin;

  /// 站内热歌榜 / 飙升榜 / 怀旧 / 粤语 / 家庭精选 + 热门搜索词。
  Future<({List<MusicChartGroup> charts, List<String> hotKeywords})>
  fetchMusicCharts({bool refresh = false}) async {
    final data = await _getJson(
      '/api/leisure/music/charts${refresh ? '?refresh=1' : ''}',
    );
    final rawCharts = data['charts'] is List
        ? data['charts'] as List
        : const [];
    final charts = <MusicChartGroup>[];
    for (final raw in rawCharts) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      final rawItems = m['items'] is List ? m['items'] as List : const [];
      charts.add(
        MusicChartGroup(
          id: (m['id'] ?? '').toString(),
          title: (m['title'] ?? '榜单').toString(),
          subtitle: (m['subtitle'] ?? '').toString(),
          items: rawItems
              .whereType<Map>()
              .map(
                (e) =>
                    LeisureRemoteTrack.fromJson(Map<String, dynamic>.from(e)),
              )
              .toList(growable: false),
        ),
      );
    }
    final hot =
        (data['hot_keywords'] is List ? data['hot_keywords'] as List : const [])
            .map((e) => e.toString())
            .where((e) => e.trim().isNotEmpty)
            .toList(growable: false);
    return (charts: charts, hotKeywords: hot);
  }

  Future<void> scrobble({
    required String trackId,
    required String title,
    String artist = '',
    required String event,
  }) async {
    try {
      await _sendJson(
        'POST',
        '/api/leisure/music/scrobble',
        body: {
          'track_id': trackId,
          'title': title,
          'artist': artist,
          'event': event,
        },
      );
    } catch (_) {
      // 播放统计非关键链路：离线或网络抖动静默忽略
    }
  }

  Future<
    ({
      String scene,
      String title,
      String subtitle,
      List<LeisureRemoteTrack> items,
    })
  >
  fetchRecommendations({bool refresh = false}) async {
    final data = await _getJson(
      '/api/leisure/music/recommendations${refresh ? '?refresh=1' : ''}',
    );
    final rawItems = data['items'] is List ? data['items'] as List : const [];
    return (
      scene: (data['scene'] ?? '').toString(),
      title: (data['title'] ?? '场景推荐').toString(),
      subtitle: (data['subtitle'] ?? '').toString(),
      items: rawItems
          .whereType<Map>()
          .map((e) => LeisureRemoteTrack.fromJson(Map<String, dynamic>.from(e)))
          .toList(growable: false),
    );
  }

  Future<bool> isRecognitionEnabled() async {
    try {
      final data = await _getJson('/api/leisure/music/recognition/status');
      return data['enabled'] == true;
    } catch (_) {
      return false;
    }
  }

  Future<({bool matched, String title, String artist, String album})>
  recognizeAudio(String audioBase64) async {
    final data = await _sendJson(
      'POST',
      '/api/leisure/music/recognition',
      body: {'audio_base64': audioBase64},
    );
    return (
      matched: data['matched'] == true,
      title: (data['title'] ?? '').toString(),
      artist: (data['artist'] ?? '').toString(),
      album: (data['album'] ?? '').toString(),
    );
  }

  Future<List<Map<String, dynamic>>> listMemberPlaylists({
    String scope = 'mine',
  }) async {
    final data = await _getJson('/api/leisure/playlists?scope=$scope');
    final raw = data['items'] is List ? data['items'] as List : const [];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList(growable: false);
  }

  Future<void> deleteMemberPlaylist(String id) async {
    await _sendJson(
      'DELETE',
      '/api/leisure/playlists/${Uri.encodeComponent(id)}',
    );
  }

  Future<void> saveMemberPlaylist({
    String? id,
    required String name,
    required List<Map<String, dynamic>> tracks,
    bool? isShared,
  }) async {
    await _sendJson(
      'POST',
      '/api/leisure/playlists',
      body: {
        if (id != null && id.isNotEmpty) 'id': id,
        'name': name,
        'tracks': tracks,
        if (isShared != null) 'is_shared': isShared,
      },
    );
  }

  // ===== v2.5.3 酷狗扫码登录、本人歌单同步、直连播放链接 =====

  Future<Map<String, dynamic>> _sendJson(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    final origin = serverOrigin;
    if (origin.isEmpty) throw Exception('尚未配置服务器地址');
    final uri = Uri.parse('$origin$path');
    final headers = <String, String>{
      ...authHeaders,
      if (body != null) 'Content-Type': 'application/json',
    };
    final http.Response res;
    if (method == 'POST') {
      res = await _http
          .post(
            uri,
            headers: headers,
            body: body != null ? jsonEncode(body) : null,
          )
          .timeout(const Duration(seconds: 20));
    } else if (method == 'DELETE') {
      res = await _http
          .delete(uri, headers: headers)
          .timeout(const Duration(seconds: 20));
    } else if (method == 'PATCH') {
      res = await _http
          .patch(
            uri,
            headers: headers,
            body: body != null ? jsonEncode(body) : null,
          )
          .timeout(const Duration(seconds: 20));
    } else {
      res = await _http
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 20));
    }
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = decoded is Map
          ? (decoded['message'] ?? decoded['error'] ?? '请求失败').toString()
          : 'HTTP ${res.statusCode}';
      throw Exception(msg);
    }
    return decoded is Map
        ? Map<String, dynamic>.from(decoded)
        : <String, dynamic>{};
  }

  Future<KugouStatus> getKugouStatus() async =>
      KugouStatus.fromJson(await _getJson('/api/leisure/kugou/status'));

  Future<({String key, String qrUrl, String qrImg})> createKugouQr() async {
    final data = await _sendJson('POST', '/api/leisure/kugou/qr/create');
    return (
      key: (data['key'] ?? '').toString(),
      qrUrl: (data['qr_url'] ?? '').toString(),
      qrImg: (data['qr_img'] ?? '').toString(),
    );
  }

  Future<({int status, String message, bool loggedIn, String? nickname})>
  checkKugouQr(String key) async {
    final data = await _getJson(
      '/api/leisure/kugou/qr/check?key=${Uri.encodeQueryComponent(key)}',
    );
    return (
      status: (data['status'] as num?)?.toInt() ?? 0,
      message: (data['message'] ?? '').toString(),
      loggedIn: data['logged_in'] == true,
      nickname: data['nickname']?.toString(),
    );
  }

  Future<KugouStatus> logoutKugou() async {
    final data = await _sendJson('POST', '/api/leisure/kugou/logout');
    final s = data['status'] is Map
        ? Map<String, dynamic>.from(data['status'] as Map)
        : const <String, dynamic>{};
    return KugouStatus.fromJson(s);
  }

  Future<KugouStatus> setKugouShareStream(bool share) async {
    final data = await _sendJson(
      'PATCH',
      '/api/leisure/kugou/settings',
      body: {'share_stream_with_family': share},
    );
    final s = data['status'] is Map
        ? Map<String, dynamic>.from(data['status'] as Map)
        : const <String, dynamic>{};
    return KugouStatus.fromJson(s);
  }

  Future<List<KugouPlaylist>> listKugouPlaylists() async {
    final data = await _getJson('/api/leisure/kugou/playlists');
    final raw = data['items'] is List ? data['items'] as List : const [];
    return raw
        .whereType<Map>()
        .map((m) => KugouPlaylist.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  Future<List<LeisureRemoteTrack>> listKugouPlaylistTracks(
    String playlistId,
  ) async {
    final data = await _getJson(
      '/api/leisure/kugou/playlists/${Uri.encodeComponent(playlistId)}/tracks',
    );
    final raw = data['items'] is List ? data['items'] as List : const [];
    return raw
        .whereType<Map>()
        .map((m) => LeisureRemoteTrack.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  /// 换取酷狗直连播放地址（手机直连酷狗 CDN，省服务器流量；失败时用 proxyUrl 兜底）。
  Future<({String directUrl, String proxyUrl})> resolveKugouPlayUrl(
    String hash,
  ) async {
    final clean = hash
        .replaceFirst(RegExp(r'^kugou:', caseSensitive: false), '')
        .trim();
    final data = await _getJson(
      '/api/leisure/kugou/play/${Uri.encodeComponent(clean)}',
    );
    return (
      directUrl: (data['direct_url'] ?? '').toString().trim(),
      proxyUrl: resolveStreamUrl((data['proxy_url'] ?? '').toString().trim()),
    );
  }

  /// v2.5.5：拉取歌词（服务端自动按 酷狗 -> LRCLIB 同步歌词库 匹配）。
  Future<({String source, String lrc, String plain, String coverUrl})>
  fetchMusicLyrics({
    String? hash,
    String? title,
    String? artist,
    int? durationMs,
  }) async {
    final params = <String>[];
    if (hash != null && hash.trim().isNotEmpty) {
      params.add('hash=${Uri.encodeQueryComponent(hash.trim())}');
    }
    if (title != null && title.trim().isNotEmpty) {
      params.add('title=${Uri.encodeQueryComponent(title.trim())}');
    }
    if (artist != null && artist.trim().isNotEmpty) {
      params.add('artist=${Uri.encodeQueryComponent(artist.trim())}');
    }
    if (durationMs != null && durationMs > 0) {
      params.add('duration_ms=$durationMs');
    }
    if (params.isEmpty) {
      return (source: 'none', lrc: '', plain: '', coverUrl: '');
    }
    final data = await _getJson(
      '/api/leisure/music/lyrics?${params.join('&')}',
    );
    return (
      source: (data['source'] ?? 'none').toString(),
      lrc: (data['lrc'] ?? '').toString(),
      plain: (data['plain'] ?? '').toString(),
      coverUrl: (data['cover_url'] ?? '').toString(),
    );
  }

  Future<LeisureSearchResult<LeisureRemoteBook>> searchBooks(
    String query,
  ) async {
    final q = Uri.encodeQueryComponent(query.trim());
    final data = await _getJson('/api/leisure/books/search?q=$q&limit=20');
    final status = data['status'] is Map
        ? Map<String, dynamic>.from(data['status'] as Map)
        : const <String, dynamic>{};
    final rawItems = data['items'] is List ? data['items'] as List : const [];
    final items = rawItems
        .whereType<Map>()
        .map((m) => LeisureRemoteBook.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    return LeisureSearchResult<LeisureRemoteBook>(
      provider: (data['provider'] ?? status['provider'] ?? '').toString(),
      label: (status['label'] ?? '在线书源').toString(),
      hint: (status['hint'] ?? '').toString(),
      items: items,
    );
  }

  Future<String> fetchBookText(String bookUrl) async {
    final u = Uri.encodeQueryComponent(bookUrl.trim());
    final data = await _getJson('/api/leisure/books/text?url=$u');
    return (data['content'] ?? '').toString();
  }
}
