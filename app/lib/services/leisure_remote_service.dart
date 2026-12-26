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
  });

  final String id;
  final String title;
  final String artist;
  final String album;
  final int durationSec;
  final String streamUrl;
  final String provider;
  final bool isLive;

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
    );
  }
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

  /// v2.5.2：通过歌单文本/链接或 AI 识图批量识别歌曲，返回候选曲目列表（可含在线音源匹配结果）。
  Future<List<({String title, String artist, LeisureRemoteTrack? matched})>>
  importPlaylist({String? text, String? imageBase64, String? imageMime}) async {
    final origin = serverOrigin;
    if (origin.isEmpty) {
      throw Exception('尚未配置服务器地址');
    }
    var outboundImageB64 = imageBase64?.trim();
    var outboundImageMime = imageMime?.trim();
    if (outboundImageB64 != null && outboundImageB64.isNotEmpty) {
      // 歌单识图会送云端视觉模型：上传前必须在本机 OCR 判定内容并满足隐私门禁。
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
    final uri = Uri.parse('$origin/api/leisure/music/import-playlist');
    final res = await _http
        .post(
          uri,
          headers: {...authHeaders, 'Content-Type': 'application/json'},
          body: jsonEncode({
            if (text != null && text.trim().isNotEmpty) 'text': text.trim(),
            if (outboundImageB64 != null && outboundImageB64.isNotEmpty)
              'image_base64': outboundImageB64,
            if (outboundImageMime != null && outboundImageMime.isNotEmpty)
              'image_mime': outboundImageMime,
          }),
        )
        .timeout(const Duration(seconds: 60));
    final decoded = jsonDecode(utf8.decode(res.bodyBytes));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final msg = decoded is Map
          ? (decoded['message'] ?? decoded['error'] ?? '导入失败').toString()
          : 'HTTP ${res.statusCode}';
      throw Exception(msg);
    }
    final tracks = (decoded is Map && decoded['tracks'] is List)
        ? decoded['tracks'] as List
        : const [];
    return tracks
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
